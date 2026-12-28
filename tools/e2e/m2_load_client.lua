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
local world = game:GetService("World")
local MAX_FRAMES = 131072
-- 旧回执的 deltaTime 多次封顶 500 ms，跨界超过该间隔时保守标缺证。
local MAX_BOUNDARY_GAP_SECONDS = 0.5
local frames = {}
local clockError
local connection = run.Heartbeat:Connect(function()
  if #frames >= MAX_FRAMES or clockError then return end
  local at = world:GetServerTime()
  if #frames > 0 and at < frames[#frames] then
    clockError = "clock_reversed"
    return
  end
  frames[#frames + 1] = at
end)

local VALID_PHASES = { sailing = true, volley = true, autoAim = true }

local function boundary_error(index, at)
  if frames[index] == at then return end
  if not frames[index] or not frames[index + 1] then return "uncovered" end
  if frames[index + 1] - frames[index] > MAX_BOUNDARY_GAP_SECONDS then return "boundary_stall" end
end

local function last_sample_index_at_or_before(at)
  local low, high = 0, #frames
  while low < high do
    local mid = math.ceil((low + high) / 2)
    if frames[mid] <= at then low = mid else high = mid - 1 end
  end
  return low
end

-- 连续有效窗的内部切点允许跨帧，真实空档两侧须分别核对心跳覆盖。
local function continuous_spans(bounds)
  if type(bounds) ~= "string" or #bounds == 0 then return {} end
  local spans = {}
  for segment in bounds:gmatch("[^,]+") do
    local phase, first, last = segment:match("^(%a+):([^:]+):([^,]+)$")
    if not VALID_PHASES[phase] then return {} end
    local startAt, endAt = tonumber(first), tonumber(last)
    local previous = spans[#spans]
    if not startAt or not endAt or startAt >= endAt or previous and startAt < previous.endAt then return {} end
    if previous and previous.phase == phase and previous.endAt == startAt then
      previous.endAt = endAt
    else
      spans[#spans + 1] = { phase = phase, startAt = startAt, endAt = endAt }
    end
  end
  return spans
end

-- 由服务端给出已结束的 (start, end]，延迟读取也只统计窗内心跳。
local function frame_report(bounds)
  local phases = {}
  for _, span in ipairs(continuous_spans(bounds)) do
    local phase, startAt, endAt = span.phase, span.startAt, span.endAt
    local state = phases[phase] or { count = 0, seconds = 0 }
    phases[phase] = state
    local before = last_sample_index_at_or_before(startAt)
    local after = last_sample_index_at_or_before(endAt)
    state.count = state.count + after - before
    state.seconds = state.seconds + (endAt - startAt)
    state.error = state.error or clockError or (before == after and "no_frames")
      or boundary_error(before, startAt) or boundary_error(after, endAt)
  end
  local fields = {}
  for _, phase in ipairs({ "sailing", "volley", "autoAim" }) do
    local state = phases[phase]
    if state and state.seconds > 0 then
      fields[#fields + 1] = phase .. "_count=" .. state.count
      fields[#fields + 1] = phase .. "_seconds=" .. string.format("%.6f", state.seconds)
      if not state.error then
        fields[#fields + 1] = phase .. "_fps=" .. string.format("%.6f", state.count / state.seconds)
      end
      fields[#fields + 1] = phase .. "_status=" .. (state.error or "ok")
    end
  end
  return table.concat(fields, " ")
end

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

function probe.read(bounds)
  local view = hud.vfx:get_debug()
  local stats = view.stats
  local cleaned = view.activeProjectileCount == 0 and view.activeEffectCount == 0
    and view.idleCannon == 0 and view.idleTorpedo == 0
    and view.activeFloatCount == 0 and view.nearbyHpBars == 0 and view.wakeEffectCount == 0
    and view.shieldEffectCount == 0 and stats.spawnedProjectiles == stats.removedProjectiles
  local line = table.concat({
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
  if bounds then return line .. " " .. frame_report(bounds) end
  return line
end

function probe.stop()
  if connection then
    connection:Disconnect()
    connection = nil
  end
  hooks.onAreaChanged, hooks.onHeartbeat = area, heartbeat
  main.loadView = nil
  return probe.read()
end

main.loadView = probe
return probe.read()
