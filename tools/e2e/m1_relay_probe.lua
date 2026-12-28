-- 在同一台 Studio 客户端上触发服务器连接回调，保留 PC 可见界面供截图。
local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE 试玩")
local main = require(run:IsServer() and "server.main" or "client.main")
if main.relayProbe then return main.relayProbe.read() end
local runtime = main.runtime
local probe = {}

if run:IsClient() then
  function probe.read()
    local snap = assert(runtime.syncState.currentSnapshot)
    local view = main.shopPanel.viewState
    return table.concat({
      "M1_RELAY_CLIENT", "entry=" .. snap.entryId, "voyage=" .. tostring(snap.voyageId),
      "epoch=" .. snap.connectionEpoch, "hp=" .. snap.combat.hp,
      "death=" .. tostring(snap.combat.death and snap.combat.death.id),
      "controllable=" .. tostring(snap.controllable),
      "hull=" .. tostring(main.shipPresentation:get_bound_ship_unit() ~= nil),
      "shopEntry=" .. tostring(view.entryId), "shopEpoch=" .. tostring(view.connectionEpoch),
      "shopVersion=" .. view.lastShopSyncVersion, "diamonds=" .. view.diamondBalance,
    }, " ")
  end

  function probe.first_input()
    local snap = assert(runtime.syncState.currentSnapshot)
    assert(snap.controllable and snap.connectionEpoch > 1, "接回可驾驶的原船后再试")
    local input = require("client.rules.input_mapper")
    local mapper = input.new()
    input.bind_ship(mapper, snap.entryId, snap.voyageId, snap.connectionEpoch)
    local cmd = input.sample(mapper, { joystick = { x = 1, y = 0, length = 1 } }, runtime.elapsedSeconds)
    local sent = runtime:send_control_input(assert(cmd.message))
    return "M1_RESET epoch=" .. sent.connectionEpoch .. " seq=" .. sent.inputSeq
  end

  function probe.stop()
    main.relayProbe = nil
    return "stopped"
  end

  main.relayProbe = probe
  return probe.read()
end

assert((main.profileBridge.isolation.testScope or ""):match("^m1_contest_%w+$"), "请使用隔离档")
local contest = assert(main.contestProbe, "请先加载争夺探针")
local player = assert(runtime.playersByAccount[contest.session("A").accountKey])
local step, firstPose, previousUnit

function probe.read()
  local ship = contest.session("A")
  local id, position = ship.accountKey, ship.shipPosition
  local unit = main.shipBody:get_ship_unit(id)
  local pose = main.shipBody:get_ship_pose(id)
  local shots = 0
  for _, item in ipairs(runtime.autoAimLog) do
    if item.accountKey == id and item.accepted then shots = shots + 1 end
  end
  local fields = { "M1_RELAY" }
  local function add(key, value) fields[#fields + 1] = key .. "=" .. tostring(value) end
  add("state", ship.state)
  add("epoch", ship.connectionEpoch)
  add("voyage", ship.voyageId)
  add("listeners", #(runtime.playerConnections[id] or {}))
  add("hp", ship.combat.hp)
  add("death", ship.combat.death and ship.combat.death.id)
  add("paused", ship.combat.death and ship.combat.death.paused)
  add("hull", unit ~= nil)
  add("sameHull", unit ~= nil and unit == previousUnit)
  add("seq", pose and pose.lastInputSeq)
  add("x", position and position.x)
  add("z", position and position.z)
  if firstPose and position then
    add("distance", math.sqrt((position.x - firstPose.x)^2 + (position.z - firstPose.z)^2))
  end
  add("auto", ship.entitlements.autoAimOwned and ship.entitlements.autoAimEnabled)
  add("autoShots", shots)
  return table.concat(fields, " ")
end

function probe.stale_shop(oldEntry)
  local actor = contest.session("A")
  assert(oldEntry ~= actor.entryId and (oldEntry or actor.connectionEpoch > 1), "需要旧入场或已接回的会话")
  local protocol = require("common.protocol.protocol")
  local packet = protocol.build_shop_state_sync({
    entryId = oldEntry or actor.entryId, connectionEpoch = oldEntry and 3 or 1,
    snapshotVersion = 2048, diamondBalance = 880, recoveryStatus = actor.recoveryStatus,
  })
  assert(protocol.validate_shop_state_sync(packet))
  runtime:send_message(actor.accountKey, packet)
  packet.connectionEpoch = nil
  packet.diamondBalance = 990
  runtime:send_message(actor.accountKey, packet)
  return "M1_OLD_SHOP entry=" .. packet.entryId .. " version=" .. packet.snapshotVersion
end

function probe.lose()
  local ship = contest.session("A")
  firstPose = ship.shipPosition
  previousUnit = main.shipBody:get_ship_unit(ship.accountKey)
  assert(runtime:lose_client(player).action == "disconnected")
  return probe.read()
end

function probe.on_move()
  local id = contest.session("A").accountKey
  local start = assert(main.shipBody:get_ship_pose(id))
  assert(not step, "已在等待新输入")
  step = run.Heartbeat:Connect(function()
    local pose = main.shipBody:get_ship_pose(id)
    if pose and (pose.lastInputEpoch > start.lastInputEpoch or pose.lastInputSeq > start.lastInputSeq) then
      step:Disconnect()
      step = nil
      probe.lose()
    end
  end)
  return probe.read()
end

function probe.relay()
  assert(runtime:relay_client(player).action == "reconnected")
  return probe.read()
end

function probe.stop()
  if step then step:Disconnect() end
  if contest.session("A").state == "disconnected" then probe.relay() end
  main.relayProbe = nil
  return probe.read()
end

main.relayProbe = probe
return probe.read()
