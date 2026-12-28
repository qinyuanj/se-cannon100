local fixture = require("tests.support.combat_runtime_fixture")
local protocol = require("common.protocol.protocol")
local registry = require("server.rules.session_registry")

local tap = { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 }

describe("SE 同名 RemoteEvent 双端接入", function()
  it("旧角色迟到的加入和移除不打断已绑定的新角色", function()
    local removed = 0
    local bus = fixture.start(nil, { onCharacterRemoving = function() removed = removed + 1 end })
    local first, second = {}, {}
    bus.player.Character = first
    bus.player.CharacterAdded:emit(first)
    bus.player.Character = second
    bus.player.CharacterAdded:emit(second)
    bus.player.CharacterAdded:emit(first)
    bus.player.CharacterRemoving:emit(first)
    assert.are.equal(tostring(second), registry.get_session(bus.server.registry, "alpha").characterId)
    assert.are.equal(second, bus.client.currentCharacter)
    assert.is_true(bus.client.syncState.readiness.character)
    assert.are.equal(0, removed)
    bus.player.CharacterRemoving:emit(second)
    assert.is_nil(bus.client.currentCharacter)
    assert.are.equal(1, removed)
  end)

  it("同船接回后重放已裁定编号，只更新回执代次，齐射只生成一次", function()
    local calls = 0
    local applied
    local bus = fixture.start({ onWeaponIntent = function(_, session, intent, now)
      calls = calls + 1
      local ship = require("common.domain.ship_stats").resolve({})
      local pose = { voyageId = session.voyageId, position = session.shipPosition, headingDeg = 0 }
      local shot = require("common.domain.ballistics").project(ship, pose, intent, now, "shot:" .. calls)
      return { accepted = true, cooldownUntil = shot.readyAt, salvo = shot.salvo }
    end }, { onWeaponReceipt = function(_, msg) applied = msg end })
    local copy = require("common.protocol.combat_protocol").copy
    -- 旧连接已送达服务端，新连接用相同的操作编号通过正常入口重发。
    local old = require("client.rules.sync_client").weapon_intent(copy(bus.client.syncState), tap, bus.now).message
    bus.remote:FireServer(old)
    bus:step(0)
    local receipt = bus.received[#bus.received - 1]
    assert.is_true(receipt.accepted)
    assert.are.equal("shot:1", receipt.salvo.id)
    bus.player.LoseClient:emit()
    bus.client:retry_sync()
    local current = bus.client.syncState.currentSnapshot
    local before = #bus.received
    bus.remote:FireServer(old)
    assert.is_nil(applied)
    local replay = bus.client:send_weapon_intent(tap)
    assert.are.equal(old.operationId, replay.operationId)
    assert.are_not.equal(old.connectionEpoch, replay.connectionEpoch)
    bus:step(0.1)
    assert.are.equal(1, calls)
    assert.are.equal(before + 1, #bus.received)
    local expected = copy(receipt)
    expected.connectionEpoch = current.connectionEpoch
    assert.are.same(expected, bus.received[before + 1])
    assert.are.same(expected, applied)
    assert.are.equal(current.snapshotVersion, registry.get_session(bus.server.registry, "alpha").snapshotVersion)
    assert.is_nil(bus.server.areaState.objects["shot:2"])
  end)

  it("顶号推送丢失时，心跳修复连接代次，旧回执与旧区域包不能污染新订阅", function()
    local bus = fixture.start()
    local state = bus.client.syncState
    local snapshot = state.currentSnapshot
    local oldArea = bus.received[#bus.received]
    bus.client:send_weapon_intent(tap)
    bus:post(0)
    bus.drop = "sync_snapshot"
    bus.player.OnRelay:emit()
    assert.are.equal(1, state.currentSnapshot.connectionEpoch)
    bus:step(1)
    assert.are.equal(2, state.currentSnapshot.connectionEpoch)
    assert.are.equal(snapshot.voyageId, state.currentSnapshot.voyageId)
    assert.is_nil(next(state.pendingWeapons))
    assert.are.equal(0, bus.client.syncStats.weapons)
    assert.is_nil(state.area.pending)
    assert.is_not_nil(state.area.objects[snapshot.voyageId])
    bus.remote.OnClientEvent:emit(oldArea)
    assert.are.equal(2, state.currentSnapshot.connectionEpoch)
    assert.are.equal(1, bus.server.syncStats.weapons)
  end)

  it("进入裁定后断线，回调在离线状态返回时不能修改本人战斗状态", function()
    local bus = fixture.start({ onWeaponIntent = function()
      coroutine.yield()
      return { accepted = false, reason = "cooldown", cooldownUntil = 35 }
    end })
    bus.client:send_weapon_intent(tap)
    local thread = coroutine.create(function() bus:post(0) end)
    assert.is_true(coroutine.resume(thread))
    assert.are.equal("suspended", coroutine.status(thread))
    bus.player.LoseClient:emit()
    assert.is_true(coroutine.resume(thread))
    bus:step(0)
    assert.are.equal(0, bus.client.syncStats.weapons)
    bus.client:retry_sync()
    assert.is_nil(bus.client.syncState.currentSnapshot.combat.cooldowns.cannon)
  end)

  it("远程意图等到物理步后受理，重复排队只判一次，回执在心跳分发", function()
    local decisions = {}
    local bus = fixture.start({ onWeaponIntent = function(_, session, intent, now)
      decisions[#decisions + 1] = { intent.operationId, session.shipPosition.x, now }
      return { accepted = false, reason = "cooldown" }
    end })
    local before = #bus.received
    local first = bus.client:send_weapon_intent(tap)
    bus.remote:FireServer(first)
    local second = bus.client:send_weapon_intent(tap)
    assert.are.same({}, decisions)
    bus.server:update_ship_pose("alpha", { x = 12, y = 0, z = 0 }, 0)
    bus:post(0.25)
    assert.are.same({ { first.operationId, 12, 5.25 }, { second.operationId, 12, 5.25 } }, decisions)
    assert.are.equal(before, #bus.received)
    bus.run.Heartbeat:emit(0.25)
    assert.are.equal(first.operationId, bus.received[before + 1].operationId)
    assert.are.equal(second.operationId, bus.received[before + 2].operationId)
    bus.client:send_weapon_intent(tap)
    bus.player.OnRelay:emit()
    bus:step(0)
    assert.are.equal(2, #decisions)
  end)

  it("每秒新操作额度耗尽后，同号仍收到原回执，超额新操作下一秒重试", function()
    local calls = 0
    local bus = fixture.start({ onWeaponIntent = function()
      calls = calls + 1
      return { accepted = false, reason = "cooldown" }
    end })
    local first = bus.client:send_weapon_intent(tap)
    for _ = 2, 30 do bus.client:send_weapon_intent(tap) end
    bus:step(0)
    local before = #bus.received
    local original = bus.received[before - 29]
    assert.are.equal(first.operationId, original.operationId)
    bus.remote:FireServer(first)
    local extra = bus.client:send_weapon_intent(tap)
    bus:step(0)
    assert.are.equal(before + 1, #bus.received)
    assert.are.same(original, bus.received[before + 1])
    assert.are.equal(30, calls)
    assert.is_not_nil(bus.client.syncState.pendingWeapons[extra.operationId])
    bus:step(1)
    bus:step(0)
    assert.are.equal(31, calls)
    assert.is_nil(next(bus.client.syncState.pendingWeapons))
  end)

  it("同船断线期间移除宝箱，恢复包丢失后重请，迟到旧快照和区域增量均无效", function()
    local bus = fixture.start()
    local state = bus.client.syncState
    local initial = state.currentSnapshot
    local box = { kind = "pickup", id = "box", item = "chest", batch = 1, position = { x = 1, y = 0, z = 0 } }
    assert.is_true(bus.server:publish_area_object(box))
    bus:step(0.1)
    local oldDelta = bus.received[#bus.received]
    assert.is_not_nil(state.area.objects.box)
    bus.player.LoseClient:emit()
    bus.server:remove_area_object("box")
    bus:step(1.1)
    bus.drop = "sync_snapshot"
    bus.client:retry_sync()
    bus:step(1.1)
    assert.are.equal(initial.voyageId, state.currentSnapshot.voyageId)
    assert.is_nil(state.area.objects.box)
    bus.remote.OnClientEvent:emit(initial)
    bus.remote.OnClientEvent:emit(oldDelta)
    assert.is_nil(state.area.objects.box)
    assert.is_false(state.awaitingSnapshot)
  end)

  for _, recovery in ipairs({ "重请本人快照", "版本心跳" }) do
    it("区域首包及十次补发都丢失后通过" .. recovery .. "恢复零版本订阅", function()
      local timeouts = 0
      local bus = fixture.start(nil, { onAreaTimeout = function() timeouts = timeouts + 1 end }, true)
      bus.dropAreas = true
      for _ = 1, 12 do bus:step(1) end
      local state = bus.client.syncState
      assert.are.equal(1, timeouts)
      assert.is_nil(state.area.pending)
      assert.are.equal(13, #bus.sent)
      assert.is_nil(bus.server.areaState.views[state.activeEntryId])
      bus.dropAreas = false
      bus.server:publish_area_object({
        kind = "pickup", id = "missed", item = "chest", batch = 2, position = { x = 1, y = 0, z = 0 },
      })
      if recovery == "重请本人快照" then bus.client:retry_sync() else bus:step(1) end
      assert.are.equal("area_request", bus.sent[#bus.sent].type)
      assert.are.equal(2, state.area.objects.missed.batch)
      assert.is_nil(state.area.pending)
    end)
  end

  it("同一 Player 顶号后丢弃旧武器和区域请求，挂起裁定恢复也不能写冷却或回执", function()
    local calls, receipts = 0, 0
    local bus = fixture.start({ onWeaponIntent = function()
      calls = calls + 1
      if calls == 1 then coroutine.yield("等待裁定") end
      return { accepted = false, reason = "cooldown", cooldownUntil = 35 }
    end }, { onWeaponReceipt = function() receipts = receipts + 1 end })
    local state = bus.client.syncState
    local sync = require("client.rules.sync_client")
    local previous = state.currentSnapshot
    local old = sync.weapon_intent(state, tap, 0).message
    local oldArea = sync.request_area(state, 0).message
    local current = sync.weapon_intent(state, tap, 0).message
    local thread = coroutine.create(function()
      bus.remote:FireServer(current)
      bus:post(0)
    end)
    local ok, waiting = coroutine.resume(thread)
    assert.is_true(ok)
    assert.are.equal("等待裁定", waiting)
    bus.player.OnRelay:emit()
    local version = registry.get_session(bus.server.registry, "alpha").snapshotVersion
    assert.is_true(coroutine.resume(thread))
    local session = registry.get_session(bus.server.registry, "alpha")
    assert.are.equal(version, session.snapshotVersion)
    assert.is_nil(session.combat.cooldowns.cannon)
    assert.are.equal(previous.voyageId, session.voyageId)
    assert.are.equal(previous.entryId, session.entryId)
    assert.are_not.equal(previous.connectionEpoch, state.currentSnapshot.connectionEpoch)
    assert.is_nil(next(state.pendingWeapons))
    local count = #bus.received
    bus.remote:FireServer(old)
    bus.remote:FireServer(oldArea)
    bus:step(0)
    assert.are.equal(count, #bus.received)
    assert.are.equal(1, calls)
    assert.are.equal(0, receipts)
    bus.client:send_weapon_intent(tap)
    bus:step(0)
    assert.are.equal(2, calls)
    assert.are.equal(1, receipts)
  end)

  it("只按剩余后炮与爆炸范围筛选，船静止时也会随弹离开视距", function()
    local bus = fixture.start()
    local server, client = bus.server, bus.client
    local stats = require("common.domain.ship_stats").resolve({})
    local pose = { position = { x = 0, y = 0, z = 0 }, headingDeg = 0, voyageId = "enemy" }
    local aim = { weapon = "cannon", aimMode = "drag", direction = { x = 1, z = 0 }, rangeFraction = 1 }
    local salvo = require("common.domain.ballistics").project(stats, pose, aim, 5, "parallel").salvo
    assert.is_true(server:publish_area_object(salvo))
    assert.is_true(server:finish_shot(salvo.id, 1))
    assert.is_true(server:finish_shot(salvo.id, 2))
    local function observe(x, z)
      server:update_ship_pose("alpha", { x = x, y = 0, z = z }, 0)
      bus:step(0)
      return client.syncState.area.objects.parallel
    end
    bus:step(0.4)
    assert.are.same({ 3 }, assert(observe(10, -103)).inFlight)
    assert.is_nil(observe(10, 103))
    assert.is_not_nil(observe(-90, -0.547))
    bus:step(0.35)
    assert.is_nil(client.syncState.area.objects.parallel)
    assert.is_not_nil(server.areaState.objects.parallel)
  end)

  for _, count in ipairs({ 3, 18 }) do
    it("终点同一步提交 " .. count .. " 发命中，查询隐藏到期弹，心跳只发一份变化", function()
      local impacts, starts, ends = {}, {}, {}
      local bus = fixture.start(nil, { onAreaChanged = function(_, _, hit, first, last)
        if hit then
          impacts[#impacts + 1] = hit.shotIndex
          if first then starts[#starts + 1] = hit.shotIndex end
          if last then ends[#ends + 1] = hit.shotIndex end
        end
      end })
      local server = bus.server
      local session = registry.get_session(server.registry, "alpha")
      local profile = count == 3 and {} or { level = 18, skills = { 27, 28, 29, 30, 31, 32 } }
      local ship = require("common.domain.ship_stats").resolve(profile)
      local ballistics = require("common.domain.ballistics")
      local salvo = ballistics.project(ship, { voyageId = session.voyageId, position = session.shipPosition,
        headingDeg = 0 }, tap, 5, "endpoints").salvo
      assert.is_true(server:publish_area_object(salvo))
      bus:step(0.5)
      local before = bus.client.syncState.area.version
      local received = #bus.received
      local expected = {}
      bus.run.PostSimulation:Connect(function()
        if count == 3 then
          local reader = { entryId = "reader", voyageId = session.voyageId, shipPosition = session.shipPosition }
          local request = require("common.protocol.combat_protocol").build_area_request(reader, "inspect")
          local reply = require("server.rules.area_sync").refresh(server.areaState, reader, bus.now, request)
          assert.is_nil(reply.objects.endpoints)
        end
        for i = 1, count do
          expected[i] = i
          local position = ballistics.sample(salvo, i, 6.25)
          assert.is_true(server:finish_shot("endpoints", i, { position = position }))
        end
        assert.are.equal(received, #bus.received)
      end)
      bus:step(0.75)
      assert.are.same(expected, impacts)
      assert.are.same({ 1 }, starts)
      assert.are.same({ count }, ends)
      assert.are.equal(before + 1, bus.client.syncState.area.version)
      assert.is_nil(bus.client.syncState.area.objects.endpoints)
      local msg = bus.received[received + 1]
      assert.are.equal("area_delta", msg.type)
      assert.are.equal(count, #msg.hits)
      assert.are.same({}, msg.objects)
      assert.are.same({ "endpoints" }, msg.removed)
      bus.remote.OnClientEvent:emit(msg)
      assert.are.same(expected, impacts)
    end)
  end

  it("先监听且只注册一次，丢首包、重复请求和角色重建沿用原船，释放一次收到本人明确回执", function()
    local spawned, cleared, received = 0, 0, {}
    local bus = fixture.start({
      onSessionSpawned = function() spawned = spawned + 1 end,
      onCustomMessage = function(server, sender, payload)
        if payload.type == "shop_open_panel_request" then
          server:send_message(sender.accountKey, protocol.build_shop_open_panel_result({
            entryId = payload.entryId, businessId = payload.businessId, allowed = false, reason = "catalog_invalid",
          }))
          return true
        end
      end,
    }, {
      onCharacterRemoving = function(client)
        assert.is_nil(client.currentCharacter)
        cleared = cleared + 1
      end,
      onWeaponReceipt = function(_, msg) received[#received + 1] = msg end,
      onCustomMessage = function(_, msg)
        if msg.type == "shop_open_panel_result" then
          received[#received + 1] = msg
          return true
        end
      end,
    }, true)
    assert.are.equal(1, bus.remote.OnServerEvent.registrations)
    assert.are.equal(1, bus.remote.OnClientEvent.registrations)
    assert.is_nil(bus.client.syncState.currentSnapshot)
    bus:step(1)
    assert.are.same(bus.sent[1], bus.sent[2])
    local snapshot = bus.client.syncState.currentSnapshot
    bus.client:retry_sync()
    bus.player.CharacterAdded:emit("first")
    bus.player.CharacterRemoving:emit("first")
    bus.player.CharacterAdded:emit("second")
    assert.are.equal(1, cleared)
    local before = #bus.sent
    local msg = bus.client:send_weapon_intent(tap)
    assert.are.equal(before + 1, #bus.sent)
    assert.are.equal(snapshot.entryId, msg.entryId)
    assert.are.equal(snapshot.voyageId, msg.voyageId)
    bus:step(0)
    assert.are.equal(msg.operationId, received[1].operationId)
    assert.are.equal("weapon_unhandled", received[1].reason)
    bus.client:send_message(protocol.build_shop_open_panel_request({
      entryId = snapshot.entryId, businessId = "auto_aim",
    }))
    assert.are.equal("catalog_invalid", received[2].reason)
    assert.are.equal(1, spawned)
    assert.are.equal(1, registry.get_occupied_capacity(bus.server.registry))
    bus:step(1)
    assert.are.equal(2, #received)
  end)

  it("顶号旧连接的消息、迟到离开和旧入场都不能夺走现有连接或触发规则", function()
    local calls, receipt = 0, nil
    local bus = fixture.start({
      onWeaponIntent = function(_, session, _, now)
        assert.are.equal("alpha", session.accountKey)
        calls = calls + 1
        return { accepted = false, reason = "cooldown", cooldownUntil = now + 1 }
      end,
    }, { onWeaponReceipt = function(_, msg) receipt = msg end })
    local previous = bus.player
    local delayed = {}
    for _, connection in ipairs(bus.server.playerConnections.alpha) do
      delayed[#delayed + 1] = connection.callback
    end
    local latest = fixture.player("alpha")
    latest.Character = "new"
    bus.players.LocalPlayer = latest
    bus.players.PlayerAdded:emit(latest)
    local current = registry.get_session(bus.server.registry, "alpha")
    for _, callback in ipairs(delayed) do callback("old") end
    local after = registry.get_session(bus.server.registry, "alpha")
    assert.are.equal("new", after.characterId)
    assert.are.equal(current.connectionEpoch, after.connectionEpoch)
    assert.are.equal(current.state, after.state)
    local old = bus.client.syncState.currentSnapshot
    local combat = require("common.protocol.combat_protocol")
    local payload = combat.build_weapon_intent(old.entryId, old.voyageId, "old", tap)
    bus.remote.OnServerEvent:emit(previous, payload)
    bus.players.PlayerRemoving:emit(previous)
    assert.are.equal(0, calls)
    bus.drop = "weapon_receipt"
    bus.client:send_weapon_intent(tap)
    bus:step(0)
    bus:step(1)
    assert.are.equal("cooldown", receipt.reason)
    assert.are.equal(6, receipt.cooldownUntil)
    assert.are.equal(1, calls)
    bus.players.PlayerRemoving:emit(latest)
    bus.players.PlayerAdded:emit(latest)
    bus.client:retry_sync()
    assert.are_not.equal(old.entryId, bus.client.syncState.activeEntryId)
    bus.remote.OnServerEvent:emit(latest, payload)
    assert.are.equal(1, calls)
    assert.are.equal("stale_entry", bus.received[#bus.received].reason)
  end)

  it("角色尚未到达即可接附近船、齐射和拾取，进出视距及离场清理沿用同一监听", function()
    local receipt, hit
    local bus = fixture.start({
      viewDistance = 10,
      onWeaponIntent = function(_, session, intent, now)
        local volley = {
          kind = "salvo", id = "s", voyageId = session.voyageId, firedAt = now,
          shipPosition = session.shipPosition, shipHeadingDeg = 0, hullTier = 1, scale = 1,
          origin = session.shipPosition, target = { x = 20, y = 0, z = 0 },
          side = "right", weapon = intent.weapon, ammo = "grape", duration = 1.25, inFlight = { 1 },
        }
        return { accepted = true, cooldownUntil = now + 2, salvo = volley }
      end,
    }, {
      onWeaponReceipt = function(_, msg) receipt = msg end,
      onAreaChanged = function(_, _, impact) hit = impact end,
    })
    local server, client = bus.server, bus.client
    local bot = server:register_bot({ accountKey = "bot" }).session
    bus:step(0.05)
    assert.are.equal("ship", client.syncState.area.objects[bot.voyageId].kind)
    server:update_ship_pose("bot", { x = 100, y = 0, z = 0 }, 0)
    bus:step(0.05)
    assert.is_nil(client.syncState.area.objects[bot.voyageId])
    local op = client:send_weapon_intent(tap)
    bus:step(0)
    assert.are.equal(op.operationId, receipt.operationId)
    bus:step(0.05)
    assert.are.equal(5.1, client.syncState.area.objects.s.firedAt)
    assert.is_true(server:finish_shot("s", 1, { position = { x = 1, y = 0, z = 0 } }))
    assert.is_nil(hit)
    bus:step(0.05)
    assert.are.equal(1, hit.shotIndex)
    assert.is_nil(client.syncState.area.objects.s)
    local player = registry.get_session(server.registry, "alpha")
    server:update_combat_state(player, { hp = 350, cooldowns = { cannon = 7 } })
    assert.are.equal(350, client.syncState.currentSnapshot.combat.hp)
    assert.is_true(server:publish_area_object({
      kind = "pickup", id = "box", batch = 7, item = "chest", position = { x = 1, y = 0, z = 0 },
    }))
    server:update_ship_pose("alpha", { x = 98, y = 0, z = 0 }, 0)
    bus:step(0.05)
    assert.is_nil(client.syncState.area.objects.box)
    assert.is_not_nil(client.syncState.area.objects[bot.voyageId])
    server:remove_bot("bot")
    bus:step(0.05)
    assert.is_nil(client.syncState.area.objects[bot.voyageId])
    assert.are.equal(1, bus.remote.OnServerEvent.registrations)
  end)

  it("区域位置只随入视、重拉与公开状态变化送达，进出视仍由移动及时触发", function()
    local bus = fixture.start({ viewDistance = 10 })
    local bot = bus.server:register_bot({ accountKey = "bot" }).session
    bus:step(0.05)
    local state = bus.client.syncState
    assert.is_not_nil(state.area.objects[bot.voyageId])
    local version = state.area.version
    assert.are.equal(0, state.area.objects[bot.voyageId].position.x)
    local function position_deltas_sent()
      local count = 0
      for _, msg in ipairs(bus.received) do
        if msg.type == "area_delta" and msg.objects[bot.voyageId] then count = count + 1 end
      end
      return count
    end
    local positionPackets = position_deltas_sent()

    bus.server:update_ship_pose("bot", { x = 5, y = 0, z = 0 }, 0)
    bus:step(0.05)
    assert.are.equal(version, state.area.version)
    assert.is_not_nil(state.area.objects[bot.voyageId])
    assert.are.equal(5, bus.server.areaState.objects[bot.voyageId].position.x)
    assert.are.equal(positionPackets, position_deltas_sent())

    bus.server:update_ship_pose("bot", { x = 15, y = 0, z = 0 }, 0)
    bus:step(0.05)
    assert.is_nil(state.area.objects[bot.voyageId])
    local outsideVersion = state.area.version
    assert.is_true(outsideVersion > version)

    bus:step(0.05)
    assert.are.equal(outsideVersion, state.area.version)

    bus.server:update_ship_pose("bot", { x = 3, y = 0, z = 0 }, 0)
    bus:step(0.05)
    assert.is_not_nil(state.area.objects[bot.voyageId])
    assert.are.equal(3, state.area.objects[bot.voyageId].position.x)
    positionPackets = position_deltas_sent()

    bus.server:update_ship_pose("bot", { x = 7, y = 0, z = 0 }, 0)
    bus:step(0.05)
    assert.are.equal(positionPackets, position_deltas_sent())
    assert.are.equal(3, state.area.objects[bot.voyageId].position.x)

    bus.client:send_message(require("client.rules.sync_client").request_area(state, bus.now).message)
    bus:step(0.05)
    assert.are.equal(7, state.area.objects[bot.voyageId].position.x)

    bus.server:update_ship_pose("bot", { x = 8, y = 0, z = 0 }, 0)
    local nextCombat = require("common.protocol.combat_protocol").copy(
      registry.get_session(bus.server.registry, "bot").combat
    )
    nextCombat.hp = 350
    assert.is_not_nil(bus.server:update_combat_state(bot, nextCombat))
    bus:step(0.05)
    assert.are.equal(350, state.area.objects[bot.voyageId].hp)
    assert.are.equal(8, state.area.objects[bot.voyageId].position.x)
  end)

  it("实机探针按同一运行编号核对原始收包、本人拒绝和心跳补发，重复接收会体现在计数中", function()
    local scene = require("common.domain.scene_config").get_scene()
    local bus = fixture.start({ combat = { scene = scene, sweep = function() end } })
    bus.server:update_ship_pose("alpha", scene.harbor.berths[1], 0)
    local function probe(side, phase)
      return fixture.probe(bus, side, phase)
    end
    assert.matches("BEGIN run=probe27 side=server", probe("server", "BEGIN"))
    local sent = probe("client", "BEGIN")
    assert.matches("BEGIN run=probe27 side=client", sent)
    local operation = assert(sent:match("operation=(%S+)"))
    local request = assert(sent:match("request=(%S+)"))
    assert.is_truthy(request:find("req", 1, true))
    assert.matches("pending=true", probe("client", "RESULT"))
    bus:step(1.1)
    for _, side in ipairs({ "server", "client" }) do
      local line = probe(side, "RESULT")
      assert.is_truthy(line:find("operation=" .. operation, 1, true))
      assert.is_truthy(line:find("request=" .. request, 1, true))
      assert.matches("listeners=1 weapons=1 areas=2", line)
      assert.matches("reason=in_harbor", line)
    end
    local result = probe("client", "RESULT")
    assert.matches("pending=false", result)
    for i = #bus.received, 1, -1 do
      if bus.received[i].type == "area_snapshot" then
        bus.remote.OnClientEvent:emit(bus.received[i])
        break
      end
    end
    assert.matches("areas=3", probe("client", "RESULT"))
  end)

  it("恢复完成与最后一条区域移除分别漏收，没有后续操作也能独立追齐两路状态", function()
    local bus = fixture.start({ requiresRecovery = function() return true end })
    local state = bus.client.syncState
    assert.is_false(state.hasAuthorizedShip)
    bus.drop = "sync_snapshot"
    bus.server:complete_recovery("alpha", { confirmedProgress = 8 })
    assert.is_false(state.hasAuthorizedShip)
    bus:step(2)
    assert.is_true(state.hasAuthorizedShip)
    assert.are.equal(8, state.currentSnapshot.confirmedProgress)
    local ship = state.currentSnapshot.voyageId
    bus.server:publish_area_object({
      kind = "pickup", id = "b", item = "bottle", batch = 1, position = { x = 1, y = 0, z = 0 },
    })
    bus:step(0.1)
    assert.is_not_nil(state.area.objects.b)
    bus.drop = "area_delta"
    bus.server:remove_area_object("b")
    bus:step(0.1)
    assert.is_not_nil(state.area.objects.b)
    local count = #bus.sent
    bus:step(2)
    assert.is_nil(state.area.objects.b)
    assert.are.equal(count + 1, #bus.sent)
    assert.are.equal("area_request", bus.sent[#bus.sent].type)
    assert.are.equal(ship, state.currentSnapshot.voyageId)
    assert.are.equal(1, registry.get_occupied_capacity(bus.server.registry))
  end)

  it("回调按当前服务端状态裁定，附近只同步舰船公开字段，私有成长变化不产生区域消息", function()
    local bus = fixture.start({
      onWeaponIntent = function(_, session)
        return { accepted = false, reason = "cooldown", cooldownUntil = session.combat.cooldowns.cannon }
      end,
    })
    local server, client = bus.server, bus.client
    local bot = server:register_bot({ accountKey = "bot" }).session
    local status = {
      hp = 400, hullTier = 1, skin = "basic", cooldowns = { cannon = 7 },
      growth = { level = 2, experience = 50, balance = 320, skills = { 10, 19 }, choices = {} },
    }
    assert.is_not_nil(server:update_combat_state(bot, status))
    bus:step(0.1)
    local public = client.syncState.area.objects[bot.voyageId]
    assert.are.equal(400, public.hp)
    assert.are.equal("basic", public.skin)
    assert.is_nil(public.growth)
    assert.is_nil(public.cooldowns)
    local baseline = client.syncState.area.version
    status.growth.balance = 220
    server:update_combat_state(bot, status)
    bus:step(0.1)
    assert.are.equal(baseline, client.syncState.area.version)
    local combat = require("common.protocol.combat_protocol")
    local request = combat.build_weapon_intent(bot.entryId, bot.voyageId, "bot-shot", tap)
    local response = server:submit_weapon_intent(bot, request)
    assert.are.equal(7, response.message.cooldownUntil)
    assert.are.equal("cooldown", response.message.reason)
  end)

  it("单个连接的异常突发意图受限，区域请求独立，未受理的意图下一秒可按原编号重试", function()
    local calls = 0
    local bus = fixture.start({
      onWeaponIntent = function()
        calls = calls + 1
        return { accepted = false, reason = "cooldown" }
      end,
    })
    for _ = 1, 31 do bus.client:send_weapon_intent(tap) end
    bus:step(0)
    assert.are.equal(30, calls)
    local state = bus.client.syncState
    local sync = require("client.rules.sync_client")
    bus.client:send_message(sync.request_area(state, 0).message)
    assert.is_nil(state.area.pending)
    bus:step(1)
    bus:step(0)
    assert.are.equal(31, calls)
    assert.is_nil(next(state.pendingWeapons))
  end)
end)
