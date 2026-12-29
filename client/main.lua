local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local release_manifest = require("common.domain.release_manifest")
local runtime = require("client.host.runtime")
local ship_presentation = require("client.host.ship_presentation")
local shop_panel = require("client.host.shop_panel")
local combat_hud = require("client.host.combat_hud")
local reward_presenter = require("client.host.reward_presenter")
local skill_panel = require("client.host.skill_panel")
local revival_panel = require("client.host.revival_panel")

local shipPresentation = ship_presentation.create()
local rewardPresenter = reward_presenter.new({ shipPresentation = shipPresentation })
local rewardHooks = reward_presenter.compose_runtime_hooks(rewardPresenter, shipPresentation.hooks)
local shopPanel = shop_panel.create()
local combatHud = combat_hud.new({ shipPresentation = shipPresentation })
local combatHooks = combat_hud.compose_runtime_hooks(combatHud, rewardHooks)
local skillPanel = skill_panel.create()
local skillHooks = skill_panel.compose_runtime_hooks(skillPanel, combatHooks)
local hooks = shop_panel.compose_runtime_hooks(shopPanel, skillHooks)
local revivalPanel = revival_panel.attach(shopPanel, hooks)

local releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
local releaseGate = {
  ok = false,
  verified = false,
  reason = "awaiting_server_handshake",
  mismatches = {},
  mode = "strict",
}

local function apply_peer_verdict(runtimeInstance, peer)
  local verdict = release_manifest.verify(releaseHandshake, peer)
  releaseGate.ok = verdict.ok
  releaseGate.verified = verdict.ok == true
  releaseGate.reason = verdict.reason
  releaseGate.mismatches = verdict.mismatches or {}
  releaseGate.peerFingerprint = verdict.peerFingerprint
  if runtimeInstance ~= nil then
    runtimeInstance.releaseGate = releaseGate
  end
  if not verdict.ok and runtimeInstance ~= nil and type(runtimeInstance.stop) == "function" then
    runtimeInstance:stop()
  end
  return verdict
end

local previousOnSnapshotApplied = hooks.onSnapshotApplied
hooks.onSnapshotApplied = function(runtimeInstance, snapshot)
  local peer = type(snapshot) == "table" and snapshot.releaseHandshake or nil
  if peer == nil and releaseGate.verified == true then
    if type(previousOnSnapshotApplied) == "function" then
      return previousOnSnapshotApplied(runtimeInstance, snapshot)
    end
    return nil
  end
  local verdict = apply_peer_verdict(runtimeInstance, snapshot or {})
  if not verdict.ok then
    return nil
  end
  if type(previousOnSnapshotApplied) == "function" then
    return previousOnSnapshotApplied(runtimeInstance, snapshot)
  end
  return nil
end

-- 首个 sync_request 在 runtime.start 内同步发出，启动窗口内先为协议构建的同步请求附加发布清单。
local originalBuildSyncRequest = protocol.build_sync_request
local bootstrapping = true
protocol.build_sync_request = function(requestId)
  local message = originalBuildSyncRequest(requestId)
  if bootstrapping and type(message) == "table" then
    message.releaseHandshake = releaseHandshake
  end
  return message
end
local okStart, started = pcall(runtime.start, hooks)
protocol.build_sync_request = originalBuildSyncRequest
if not okStart then
  error(started)
end
local instance = started

releaseHandshake = release_manifest.attach_to_banner(instance.banner, constants.SIDES.CLIENT)
instance.releaseHandshake = releaseHandshake
instance.releaseGate = releaseGate
function instance:verify_peer_release(peer)
  return apply_peer_verdict(self, peer)
end

local baseSendMessage = instance.send_message
function instance:send_message(message)
  if type(message) == "table" and message.type == constants.MESSAGE_TYPES.SYNC_REQUEST then
    message.releaseHandshake = releaseHandshake
  end
  return baseSendMessage(self, message)
end

return {
  side = constants.SIDES.CLIENT,
  banner = instance.banner,
  runtime = instance,
  releaseHandshake = instance.releaseHandshake,
  releaseGate = releaseGate,
  shipPresentation = shipPresentation,
  shopPanel = shopPanel,
  combatHud = combatHud,
  rewardPresenter = rewardPresenter,
  skillPanel = skillPanel,
  revivalPanel = revivalPanel,
}
