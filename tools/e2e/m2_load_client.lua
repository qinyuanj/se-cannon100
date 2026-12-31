-- 世界时钟在线采样与同机日志离线复算共用帧窗判据，各自只接收同一时钟域的时间。
local MAX_FRAMES = 131072
-- 旧回执的 deltaTime 多次封顶 500 ms，跨界超过该间隔时保守标缺证。
local MAX_BOUNDARY_GAP_SECONDS = 0.5
local trustedFrames = {}
local lastObserved
local clockError
local function observe_clock(at, recordFrame)
  if clockError then return end
  if lastObserved ~= nil and at < lastObserved then
    clockError = "clock_reversed"
    return
  end
  lastObserved = at
  if recordFrame and #trustedFrames < MAX_FRAMES then
    trustedFrames[#trustedFrames + 1] = at
  end
end

local VALID_PHASES = { sailing = true, volley = true, autoAim = true }
local frozenWindows = {}
local ERROR_PRIORITY = {
  boundary_stall = 1,
  uncovered = 2,
  no_frames = 3,
  clock_reversed = 4,
}

local function merge_error(current, candidate)
  if not candidate then return current end
  if not current or ERROR_PRIORITY[candidate] > ERROR_PRIORITY[current] then
    return candidate
  end
  return current
end

local function last_index_at_or_before(frames, at)
  local low, high = 0, #frames
  while low < high do
    local mid = math.ceil((low + high) / 2)
    if frames[mid] <= at then low = mid else high = mid - 1 end
  end
  return low
end

local function locate_window(frames, startAt, endAt)
  local leftIndex = last_index_at_or_before(frames, startAt)
  local rightIndex = last_index_at_or_before(frames, endAt)
  return leftIndex, rightIndex
end

local function left_boundary_error(frames, leftIndex, startAt)
  if leftIndex > 0 and frames[leftIndex] == startAt then return end
  local nextIndex = leftIndex + 1
  if leftIndex == 0 or not frames[nextIndex] then return "uncovered" end
  if frames[nextIndex] - frames[leftIndex] > MAX_BOUNDARY_GAP_SECONDS then return "boundary_stall" end
end

local function right_boundary_error(frames, rightIndex, endAt)
  local nextIndex = rightIndex + 1
  if rightIndex == 0 or not frames[nextIndex] then return "uncovered" end
  if frames[rightIndex] == endAt then return end
  if frames[nextIndex] - frames[rightIndex] > MAX_BOUNDARY_GAP_SECONDS then return "boundary_stall" end
end

local function evaluate_window(frames, leftIndex, rightIndex, startAt, endAt)
  if leftIndex == rightIndex then return "no_frames" end
  local leftError = left_boundary_error(frames, leftIndex, startAt)
  local rightError = right_boundary_error(frames, rightIndex, endAt)
  return merge_error(leftError, rightError)
end

local function get_frozen_window(phase, startAt, endAt)
  local byStart = frozenWindows[phase]
  byStart = byStart and byStart[startAt]
  return byStart and byStart[endAt]
end

local function freeze_window(phase, startAt, endAt, count, error)
  local byStart = frozenWindows[phase]
  if not byStart then
    byStart = {}
    frozenWindows[phase] = byStart
  end
  local byEnd = byStart[startAt]
  if not byEnd then
    byEnd = {}
    byStart[startAt] = byEnd
  end
  local result = { count = count, error = error }
  byEnd[endAt] = result
  return result
end

local function window_result(phase, startAt, endAt)
  local frozen = get_frozen_window(phase, startAt, endAt)
  if frozen then return frozen.count, frozen.error end
  local leftIndex, rightIndex = locate_window(trustedFrames, startAt, endAt)
  local count = rightIndex - leftIndex
  if not clockError and (#trustedFrames == 0 or trustedFrames[#trustedFrames] <= endAt) then
    return count, "uncovered"
  end
  local error = clockError or evaluate_window(trustedFrames, leftIndex, rightIndex, startAt, endAt)
  frozen = freeze_window(phase, startAt, endAt, count, error)
  return frozen.count, frozen.error
end

-- 服务端 span 逐一保留，相邻同 phase 也不能拼接，避免掩盖整窗缺帧。
local function parse_spans(bounds)
  if type(bounds) ~= "string" or #bounds == 0 then return {} end
  local spans = {}
  for segment in bounds:gmatch("[^,]+") do
    local phase, first, last = segment:match("^(%a+):([^:]+):([^,]+)$")
    if not VALID_PHASES[phase] then return {} end
    local startAt, endAt = tonumber(first), tonumber(last)
    local previous = spans[#spans]
    if not startAt or not endAt or startAt >= endAt or previous and startAt < previous.endAt then return {} end
    spans[#spans + 1] = { phase = phase, startAt = startAt, endAt = endAt }
  end
  return spans
end

-- 由服务端给出已结束的 (start, end]，延迟读取也只统计窗内心跳。
local function frame_report(bounds)
  local phases = {}
  for _, span in ipairs(parse_spans(bounds)) do
    local phase, startAt, endAt = span.phase, span.startAt, span.endAt
    local state = phases[phase] or { count = 0, seconds = 0 }
    phases[phase] = state
    local count, error = window_result(phase, startAt, endAt)
    state.count = state.count + count
    state.seconds = state.seconds + (endAt - startAt)
    state.error = merge_error(state.error, error)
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

if not game then
  return { observe = observe_clock, spans = parse_spans, report = frame_report }
end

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
local loggedFrames
local connection = run.Heartbeat:Connect(function()
  if loggedFrames then
    loggedFrames = loggedFrames + 1
    print("M2_FRAME " .. loggedFrames)
  end
  observe_clock(world:GetServerTime(), true)
end)

function probe.startLog()
  loggedFrames = loggedFrames or 0
  return probe.read()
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
    and view.pendingDestroy == 0 and view.activeRemoteShips == 0
    and view.idleCannon == 0 and view.idleTorpedo == 0 and view.idleShips == 0
    and view.activeFloatCount == 0 and view.idleFloats == 0 and view.nearbyHpBars == 0 and view.wakeEffectCount == 0
    and view.shieldEffectCount == 0 and stats.spawnedProjectiles == stats.removedProjectiles
  local line = table.concat({
    "M2_VIEW", "run=" .. main.runtime.banner.runId, "packets=" .. packets,
    "maxPacketHits=" .. maxPacketHits, "victims=" .. victims, "sample=" .. sample, "latest=" .. latest,
    "visibleText=" .. visibleText, "maxFloats=" .. maxFloats, "damageTexts=" .. stats.damageTexts,
    "impacts=" .. stats.impacts, "duplicates=" .. stats.duplicateHitsIgnored, "sinks=" .. stats.sinkSounds,
    "spawned=" .. stats.spawnedProjectiles, "removed=" .. stats.removedProjectiles,
    "idleCannon=" .. view.idleCannon, "idleTorpedo=" .. view.idleTorpedo, "idleShips=" .. view.idleShips,
    "idleEffects=" .. view.idleEffects, "activeRemoteShips=" .. tostring(view.activeRemoteShips),
    "idleFloats=" .. view.idleFloats,
    "pendingDestroy=" .. view.pendingDestroy,
    "peakActive=" .. (view.peakActive or 0),
    "loopReused=" .. (view.loopReused or 0),
    "loopCreated=" .. (view.loopCreated or 0),
    "loopReuseRate=" .. string.format("%.6f", tonumber(view.loopReuseRate) or 0),
    "p0HardDropped=" .. (view.p0HardDropped or 0),
    "loggedFrames=" .. (loggedFrames or 0),
    "projectiles=" .. view.activeProjectileCount, "effects=" .. view.activeEffectCount,
    "floats=" .. view.activeFloatCount, "bars=" .. view.nearbyHpBars,
    "wakes=" .. view.wakeEffectCount, "shields=" .. view.shieldEffectCount,
    "statuses=" .. (view.statusEffectCount or 0), "cleaned=" .. tostring(cleaned),
  }, " ")
  if bounds then
    observe_clock(world:GetServerTime(), false)
    return line .. " " .. frame_report(bounds)
  end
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
