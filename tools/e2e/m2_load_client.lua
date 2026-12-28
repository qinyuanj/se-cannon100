-- 只在本轮负载期间旁听区域包，保留一条可与服务端逐弹核对的受击记录。
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsClient(), "仅限 Studio 客户端")
local main = require("client.main")
if main.loadView then return main.loadView.read() end

local hud, hooks = main.combatHud, main.runtime.hooks
local area, heartbeat = hooks.onAreaChanged, hooks.onHeartbeat
local camera = game:GetService("CameraService")
local packets, packetHits, maxPacketHits, victims = 0, 0, 0, 0
local sample, visibleText, maxFloats = "none", "none", 0
local probe = {}
local latest = "none"

function hooks.onAreaChanged(instance, objects, hit, first, last)
  if first then packets, packetHits = packets + 1, 0 end
  if hit then
    packetHits = packetHits + 1
    if hit.targetVoyageId and hit.hp then
      victims = victims + 1
      latest = string.format("%s:%d:%s:%.6f", hit.salvoId, hit.shotIndex, hit.targetVoyageId, hit.hp)
      if sample == "none" then sample = latest end
    end
  end
  if last then maxPacketHits = math.max(maxPacketHits, packetHits) end
  return area(instance, objects, hit, first, last)
end

function hooks.onHeartbeat(...)
  heartbeat(...)
  local floats = hud.vfx.floats
  maxFloats = math.max(maxFloats, #floats)
  if visibleText ~= "none" or not camera.WorldToViewportPoint then return end
  for _, item in ipairs(floats) do
    if item.node.Visible and item.label.Visible then
      local point, visible = camera:WorldToViewportPoint(item.node.Position)
      if visible then
        visibleText = string.format("%s:%s:%.0f,%.0f", item.targetId, item.label.Text, point.x, point.y)
        break
      end
    end
  end
end

function probe.read()
  local view = hud.vfx:get_debug()
  local stats = view.stats
  local cleaned = view.activeProjectileCount == 0 and view.activeEffectCount == 0
    and view.idleCannon == 0 and view.idleTorpedo == 0
    and view.activeFloatCount == 0 and view.nearbyHpBars == 0 and view.wakeEffectCount == 0
    and view.shieldEffectCount == 0 and stats.spawnedProjectiles == stats.removedProjectiles
  return table.concat({
    "M2_VIEW", "run=" .. main.runtime.banner.runId, "packets=" .. packets,
    "maxPacketHits=" .. maxPacketHits, "victims=" .. victims, "sample=" .. sample, "latest=" .. latest,
    "visibleText=" .. visibleText, "maxFloats=" .. maxFloats, "damageTexts=" .. stats.damageTexts,
    "impacts=" .. stats.impacts, "duplicates=" .. stats.duplicateHitsIgnored, "sinks=" .. stats.sinkSounds,
    "spawned=" .. stats.spawnedProjectiles, "removed=" .. stats.removedProjectiles,
    "idleCannon=" .. view.idleCannon, "idleTorpedo=" .. view.idleTorpedo,
    "projectiles=" .. view.activeProjectileCount, "effects=" .. view.activeEffectCount,
    "floats=" .. view.activeFloatCount, "bars=" .. view.nearbyHpBars,
    "wakes=" .. view.wakeEffectCount, "shields=" .. view.shieldEffectCount, "cleaned=" .. tostring(cleaned),
  }, " ")
end

function probe.stop()
  hooks.onAreaChanged, hooks.onHeartbeat = area, heartbeat
  main.loadView = nil
  return probe.read()
end

main.loadView = probe
return probe.read()
