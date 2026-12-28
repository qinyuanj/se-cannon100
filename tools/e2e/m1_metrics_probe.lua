-- Studio 客户端。固定 1ms 桶近似最慢 1% 帧的均值，长稳期间内存用量固定。
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsClient(), "只在 Studio 客户端采集")
local main = require("client.main")
if main.metricsProbe then return main.metricsProbe.read() end

local world = game:GetService("World")
local profileService = game:GetService("ProfileService")
local startRun = main.runtime.banner.runId
local HISTOGRAM_SLOTS = 1001
local function sample_scene(state, rate)
  if type(rate) == "number" and rate > 0 then
    state.renderSamples = state.renderSamples + 1
    state.renderSum = state.renderSum + rate
    state.renderMin = math.min(state.renderMin or rate, rate)
  end
end

local function heap_kib()
  if type(collectgarbage) == "function" then
    local ok, value = pcall(collectgarbage, "count")
    if ok and type(value) == "number" then return value end
  end
end

local function start()
  return {
    samples = 0, sumDt = 0, maxDt = 0, over50 = 0, renderSamples = 0, renderSum = 0,
    counts = {}, sums = {}, started = world:GetServerTime(), startHeap = heap_kib(),
  }
end

local total, window = start(), nil
local nextSample = 1
local function sample_render()
  local ok, scene = pcall(profileService.GetSceneProfileData, profileService)
  local rate = ok and scene and scene.render_rate
  sample_scene(total, rate)
  if window then sample_scene(window, rate) end
end

local function sample_frame(state, deltaTime)
  state.samples = state.samples + 1
  state.sumDt = state.sumDt + deltaTime
  state.maxDt = math.max(state.maxDt, deltaTime)
  if deltaTime > 0.05 then state.over50 = state.over50 + 1 end
  local slot = math.min(HISTOGRAM_SLOTS, math.floor(deltaTime * 1000) + 1)
  state.counts[slot] = (state.counts[slot] or 0) + 1
  state.sums[slot] = (state.sums[slot] or 0) + deltaTime
end

sample_render()
local connection = run.Heartbeat:Connect(function(deltaTime)
  if not (deltaTime > 0 and deltaTime < math.huge) then return end
  sample_frame(total, deltaTime)
  if window then sample_frame(window, deltaTime) end
  if total.sumDt >= nextSample then
    nextSample = total.sumDt + 1
    sample_render()
  end
end)

local function low1_fps(state)
  if state.samples == 0 then return nil end
  local want = math.max(1, math.floor(state.samples * 0.01))
  local remaining, totalDt = want, 0
  for i = HISTOGRAM_SLOTS, 1, -1 do
    local count = state.counts[i] or 0
    if count > 0 then
      if remaining >= count then
        totalDt = totalDt + state.sums[i]
        remaining = remaining - count
      else
        totalDt = totalDt + state.sums[i] * (remaining / count)
        remaining = 0
      end
      if remaining == 0 then break end
    end
  end
  if totalDt > 0 then return want / totalDt end
end

local probe = {}
local final
local function report(state)
  assert(main.runtime.banner.runId == startRun, "运行号已切换")
  if final then return final end
  local fields = { "M1_METRICS", "run=" .. startRun }
  local function add(key, value)
    fields[#fields + 1] = key .. "=" .. (value and string.format("%.6f", value) or "none")
  end
  -- 直接读 SE 世界时间，剔除 GM 对玩法倒计时的偏移。
  add("duration_s", world:GetServerTime() - state.started)
  add("sample_count", state.samples)
  add("frame_time_s", state.sumDt)
  add("avg_fps", state.samples > 0 and state.samples / state.sumDt)
  add("low1_fps", low1_fps(state))
  add("max_frame_ms", state.maxDt * 1000)
  add("over_50ms_count", state.over50)
  add("render_samples", state.renderSamples)
  add("render_fps_avg", state.renderSamples > 0 and state.renderSum / state.renderSamples)
  add("render_fps_min", state.renderMin)
  add("lua_start_kib", state.startHeap)
  add("lua_end_kib", heap_kib())
  return table.concat(fields, " ")
end

function probe.read() return report(total) end

function probe.split()
  local line = report(window or total)
  window = start()
  return line
end

function probe.stop()
  if not final then
    connection:Disconnect()
    final = probe.read()
  end
  return final
end
main.metricsProbe = probe
return probe.read()
