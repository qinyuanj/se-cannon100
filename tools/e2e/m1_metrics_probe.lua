-- 单局帧指标探针：经 editor-cli 在 Studio 客户端或服务端注入一次启动，重复注入只读不重置。
--   启动：Read-DuelProbe side m1_metrics_probe
--   长稳读取：require('<side>.main').metricsProbe.read()（可重复调用，累计同一窗口）
--   结束：require('<side>.main').metricsProbe.stop()（断开监听、冻结读数，之后 read 仍返回同一结果）
-- 口径：优先客户端 RenderStepped（若宿主实际提供且可连接），否则 Heartbeat；帧间隔来自回调 deltaTime。
-- 1% 低帧为最慢 max(1, floor(n*0.01)) 个帧间隔均值的倒数，直方图桶宽 1ms，桶内按均值插值。

local run = game:GetService("RunService")
if not run:IsStudio() then return "M1_METRICS ok=false error=not_studio" end
local isClient = run:IsClient() == true
local isServer = run:IsServer() == true
if not isClient and not isServer then return "M1_METRICS ok=false error=unknown_side" end

local side = isClient and "client" or "server"
local main = require(side .. ".main")
local existing = main.metricsProbe
if existing and type(existing.read) == "function" then
  local banner = main.runtime and main.runtime.banner
  local currentRun = banner and banner.runId
  if existing.runId == currentRun then
    return existing.read("reinject")
  end
  if type(existing.stop) == "function" then existing.stop() end
end

local world = game:GetService("World")
local profileService = game:GetService("ProfileService")
local banner = assert(main.runtime and main.runtime.banner, "缺少 runtime.banner")
local startRun = banner.runId
local bannerSession = banner.playSessionId
local HISTOGRAM_SLOTS = 1001

local bucketCounts = {}
local bucketSums = {}
for i = 1, HISTOGRAM_SLOTS do
  bucketCounts[i] = 0
  bucketSums[i] = 0
end

local function finite_number(value)
  return type(value) == "number" and value == value and value > -math.huge and value < math.huge
end

local function token(value)
  if value == nil or value == "" then return "none" end
  return tostring(value):gsub("%s+", "_")
end

local function num(value, pattern)
  if not finite_number(value) then return "none" end
  return string.format(pattern or "%.4f", value)
end

local function integer(value)
  if not finite_number(value) then return "none" end
  return string.format("%.0f", value)
end

local function read_clock(kind)
  local ok, value = pcall(function()
    if kind == "server_time" then
      return world:GetServerTime()
    elseif kind == "os_clock" then
      return os.clock()
    end
    return nil
  end)
  if ok and finite_number(value) then return value end
  return nil
end

local clockKind = "none"
local startClock
if read_clock("server_time") ~= nil then
  clockKind = "server_time"
  startClock = read_clock(clockKind)
elseif read_clock("os_clock") ~= nil then
  clockKind = "os_clock"
  startClock = read_clock(clockKind)
end

local clockSource = "none"
if clockKind == "server_time" then clockSource = "World.GetServerTime"
elseif clockKind == "os_clock" then clockSource = "os.clock" end

local state = {
  samples = 0,
  callbacks = 0,
  invalidDt = 0,
  sumDt = 0,
  maxDt = 0,
  over33 = 0,
  over50 = 0,
  stopped = false,
  connections = {},
  renderClock = 0,
  renderAttempts = 0,
  renderSamples = 0,
  renderSum = 0,
  renderMin = nil,
  renderLast = nil,
  luaClock = 0,
  luaMemStart = nil,
  luaMemLast = nil,
  luaMemMin = nil,
  luaMemMax = nil,
  luaMemSamples = 0,
}

local function update_lua_memory()
  local ok, kb = pcall(collectgarbage, "count")
  if not ok or not finite_number(kb) or kb < 0 then return false end
  state.luaMemLast = kb
  state.luaMemMin = state.luaMemMin and math.min(state.luaMemMin, kb) or kb
  state.luaMemMax = state.luaMemMax and math.max(state.luaMemMax, kb) or kb
  state.luaMemSamples = state.luaMemSamples + 1
  return true
end

local function sample_render_rate()
  state.renderAttempts = state.renderAttempts + 1
  if not profileService then return false end
  local ok, rate = pcall(function()
    local data = profileService:GetSceneProfileData()
    return data and data.render_rate or nil
  end)
  if not ok or not finite_number(rate) or rate < 0 then return false end
  state.renderLast = rate
  state.renderSum = state.renderSum + rate
  state.renderMin = state.renderMin and math.min(state.renderMin, rate) or rate
  state.renderSamples = state.renderSamples + 1
  return true
end

sample_render_rate()
state.luaMemStart = update_lua_memory() and state.luaMemLast or nil

local function on_frame(deltaTime)
  state.callbacks = state.callbacks + 1
  if not finite_number(deltaTime) or deltaTime <= 0 then
    state.invalidDt = state.invalidDt + 1
    return
  end

  state.samples = state.samples + 1
  state.sumDt = state.sumDt + deltaTime
  if deltaTime > state.maxDt then state.maxDt = deltaTime end
  if deltaTime > 0.03334 then state.over33 = state.over33 + 1 end
  if deltaTime > 0.05 then state.over50 = state.over50 + 1 end

  local slot = math.min(HISTOGRAM_SLOTS, math.floor(deltaTime * 1000) + 1)
  bucketCounts[slot] = bucketCounts[slot] + 1
  bucketSums[slot] = bucketSums[slot] + deltaTime

  state.renderClock = state.renderClock + deltaTime
  if state.renderClock >= 1 then
    state.renderClock = 0
    sample_render_rate()
  end
  state.luaClock = state.luaClock + deltaTime
  if state.luaClock >= 5 then
    state.luaClock = 0
    update_lua_memory()
  end
end

local clockName, fpsScope, clockFallback = "Heartbeat", "logic_frame_interval", isClient
local function connect_signal(signal)
  local ok, connection = pcall(function() return signal:Connect(on_frame) end)
  if ok and connection then
    state.connections[#state.connections + 1] = connection
    return true
  end
  return false
end

if isClient then
  local okRender, renderSignal = pcall(function() return run.RenderStepped end)
  if okRender and renderSignal and connect_signal(renderSignal) then
    clockName, fpsScope = "RenderStepped", "render_frame_interval"
    clockFallback = false
  end
end

if clockName == "Heartbeat" and not connect_signal(run.Heartbeat) then
  return string.format("M1_METRICS ok=false error=connect_failed run=%s start_run=%s side=%s",
    token(banner.runId), token(startRun), side)
end

local function low1_values()
  if state.samples == 0 then return nil, nil, 0 end
  local want = math.max(1, math.floor(state.samples * 0.01))
  local remaining, totalDt = want, 0
  for i = HISTOGRAM_SLOTS, 1, -1 do
    local count = bucketCounts[i]
    if count > 0 then
      if remaining >= count then
        totalDt = totalDt + bucketSums[i]
        remaining = remaining - count
      else
        totalDt = totalDt + bucketSums[i] * (remaining / count)
        remaining = 0
      end
      if remaining == 0 then break end
    end
  end
  if remaining > 0 then return nil, nil, want end
  local meanDt = totalDt / want
  if meanDt <= 0 then return nil, meanDt * 1000, want end
  return 1 / meanDt, meanDt * 1000, want
end

local probe = { runId = startRun }
main.metricsProbe = probe

local function format_line(mode)
  local currentBanner = main.runtime and main.runtime.banner or banner
  local currentRun = currentBanner and currentBanner.runId
  local duration, durationStatus
  if state.stopped then
    duration, durationStatus = state.frozenDuration, state.frozenDurationStatus
  else
    local nowValue = read_clock(clockKind)
    if not nowValue or not startClock then
      durationStatus = "clock_unavailable"
    elseif nowValue < startClock then
      durationStatus = "clock_regressed"
    else
      duration, durationStatus = nowValue - startClock, "ok"
    end
  end

  local luaCurrent, luaCurrentOk
  if state.stopped then
    luaCurrent, luaCurrentOk = state.finalLuaMem, state.finalLuaMem ~= nil
  else
    luaCurrentOk = update_lua_memory()
    if luaCurrentOk then luaCurrent = state.luaMemLast end
  end
  luaCurrentOk = luaCurrentOk and luaCurrent ~= nil
  local luaDelta
  if finite_number(luaCurrent) and finite_number(state.luaMemStart) then
    luaDelta = luaCurrent - state.luaMemStart
  end

  local avgFps = state.samples > 0 and state.sumDt > 0 and (state.samples / state.sumDt) or nil
  local avgMs = state.samples > 0 and (state.sumDt * 1000 / state.samples) or nil
  local low1Fps, low1Ms, low1Count = low1_values()
  local maxMs = state.maxDt > 0 and state.maxDt * 1000 or nil
  local over33Pct = state.samples > 0 and (state.over33 * 100 / state.samples) or nil
  local over50Pct = state.samples > 0 and (state.over50 * 100 / state.samples) or nil
  local renderAvg = state.renderSamples > 0 and (state.renderSum / state.renderSamples) or nil
  local renderStatus = state.renderSamples > 0 and "ok" or "missing"
  local luaStatus = luaCurrentOk and "ok" or "missing"

  return table.concat({
    "M1_METRICS", "ok=true", "mode=" .. mode,
    "side=" .. side, "run=" .. token(currentRun), "start_run=" .. token(startRun),
    "run_changed=" .. tostring(currentRun ~= startRun),
    "banner_session=" .. token(currentBanner and currentBanner.playSessionId),
    "start_banner_session=" .. token(bannerSession),
    "state=" .. (state.stopped and "stopped" or "running"),
    "clock=" .. clockName, "fps_scope=" .. fpsScope, "clock_fallback=" .. tostring(clockFallback),
    "sample_unit=valid_frame_interval", "sample_status=" .. (state.samples > 0 and "ok" or "empty"),
    "callbacks=" .. integer(state.callbacks), "samples=" .. integer(state.samples),
    "invalid_dt=" .. integer(state.invalidDt),
    "duration_s=" .. num(duration, "%.4f"), "duration_status=" .. durationStatus,
    "clock_source=" .. clockSource, "frame_time_s=" .. num(state.sumDt, "%.6f"),
    "avg_fps=" .. num(avgFps), "avg_frame_ms=" .. num(avgMs),
    "avg_fps_method=frames_over_sum_dt",
    "low1_fps=" .. num(low1Fps), "low1_frame_ms=" .. num(low1Ms),
    "low1_frame_count=" .. integer(low1Count),
    "low1_method=hist1ms_slowest_mean_reciprocal",
    "max_frame_ms=" .. num(maxMs, "%.3f"),
    "over33_count=" .. integer(state.over33), "over50_count=" .. integer(state.over50),
    "over33_pct=" .. num(over33Pct, "%.3f"), "over50_pct=" .. num(over50Pct, "%.3f"),
    "over33_threshold_ms=33.34", "over50_threshold_ms=50",
    "render_status=" .. renderStatus, "render_attempts=" .. integer(state.renderAttempts),
    "render_samples=" .. integer(state.renderSamples),
    "render_fps_avg=" .. num(renderAvg), "render_fps_last=" .. num(state.renderLast),
    "render_fps_min=" .. num(state.renderMin),
    "render_scope=GetSceneProfileData_render_rate_1s_active_time_samples",
    "lua_mem_status=" .. luaStatus, "lua_mem_samples=" .. integer(state.luaMemSamples),
    "lua_mem_start_kb=" .. num(state.luaMemStart, "%.1f"),
    "lua_mem_current_kb=" .. num(luaCurrent, "%.1f"),
    "lua_mem_min_kb=" .. num(state.luaMemMin, "%.1f"),
    "lua_mem_max_kb=" .. num(state.luaMemMax, "%.1f"),
    "lua_mem_delta_kb=" .. num(luaDelta, "%.1f"),
    "lua_mem_scope=collectgarbage_count_KB_start_5s_and_reads",
  }, " ")
end

function probe.read(mode)
  return format_line(mode or "read")
end

function probe.stop()
  if not state.stopped then
    local nowValue = read_clock(clockKind)
    if nowValue and startClock and nowValue >= startClock then
      state.frozenDuration, state.frozenDurationStatus = nowValue - startClock, "ok"
    else
      state.frozenDurationStatus = (nowValue and startClock) and "clock_regressed" or "clock_unavailable"
    end
    state.finalLuaMem = update_lua_memory() and state.luaMemLast or nil
    state.stopped = true
    for _, connection in ipairs(state.connections) do
      pcall(function() connection:Disconnect() end)
    end
    state.connections = {}
  end
  return format_line("stop")
end

return probe.read("start")
