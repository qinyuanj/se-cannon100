-- 由 m1_sync.ps1 在同一 Studio 会话注入。复用正常入口，按原始收包计数检查重复监听。
local side, phase, runId = "__SIDE__", "__PHASE__", "__RUN_ID__"
assert(game:GetService("RunService"):IsStudio(), "仅限 Studio")
assert(side == "client" or side == "server", "未知端")
local runtime = require(side .. ".main").runtime
local stats = assert(runtime.syncStats, "缺少双端收包统计")
local session, operation, request, reason
local pending = false
local weapons, areas = stats.weapons, stats.areas

if side == "server" then
  for _, player in pairs(runtime.registry.sessionsByAccount) do
    if player.actorKind == "player" then
      assert(not session, "需要单个 PC 玩家")
      session = player
    end
  end
  assert(session and session.state == "active", "玩家尚未出船")
  local harbor = require("common.domain.scene_config").get_scene().harbor
  assert(require("server.rules.combat_geometry").in_harbor(harbor, session.shipPosition), "请停在港内再检查同步")
  local receipt = session.weaponReceipts[stats.operationId]
  reason = receipt and receipt.reason
else
  local state = runtime.syncState
  session = assert(state.currentSnapshot, "本人快照尚未到达")
  if phase == "BEGIN" then
    assert(state.hasAuthorizedShip and not state.awaitingSnapshot and not state.area.pending
      and not next(state.pendingWeapons), "等待首包、区域与操作同步完成")
    local heading = math.rad(session.shipHeadingDeg)
    local msg = assert(runtime:send_weapon_intent({
      weapon = "cannon", aimMode = "tap", rangeFraction = 1,
      direction = { x = math.sin(heading), z = math.cos(heading) },
    }))
    operation = msg.operationId
    -- 在客户端隔离模拟漏发首次区域请求，随后只能由正常 Heartbeat 发出同号补发。
    request = require("client.rules.sync_client").request_area(state, runtime.elapsedSeconds).message.requestId
  end
  pending = state.area.pending ~= nil or next(state.pendingWeapons) ~= nil
  reason = stats.reason
end

local line = string.format(
  "M1_SYNC %s run=%s side=%s listeners=%d weapons=%d areas=%d operation=%s request=%s pending=%s reason=%s entry=%s voyage=%s version=%d build=%s protocol=%d runtime=%s",
  phase, runId, side, stats.listeners, weapons, areas, tostring(operation or stats.operationId),
  tostring(request or stats.requestId), tostring(pending), tostring(reason), session.entryId,
  session.voyageId, session.snapshotVersion, runtime.banner.buildTag, runtime.banner.protocolVersion, runtime.banner.runId
)
print(line)
return line
