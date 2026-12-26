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
end)
