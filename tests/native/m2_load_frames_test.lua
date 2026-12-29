local signal = require("tests.support.ordered_signal")
local seam = require("tools.seam")

local function client(sink)
  local heartbeat, serverTime, previousTime = signal(), 0, 0
  local services = {
    RunService = { IsStudio = function() return true end, IsClient = function() return true end, Heartbeat = heartbeat },
    World = { GetServerTime = function() return serverTime end },
    ProfileService = {},
  }
  local main = {
    runtime = { banner = { runId = "client" }, hooks = {} },
    combatHud = { vfx = { get_debug = function()
      return {
        activeProjectileCount = 0, activeEffectCount = 0, activeFloatCount = 0, nearbyHpBars = 0, pendingDestroy = 0,
        activeRemoteShips = 0, idleFloats = 0,
        idleCannon = 0, idleTorpedo = 0, idleShips = 0, idleEffects = 0, wakeEffectCount = 0, shieldEffectCount = 0,
        stats = { spawnedProjectiles = 0, removedProjectiles = 0, damageTexts = 0,
          impacts = 0, duplicateHitsIgnored = 0, sinkSounds = 0 },
      }
    end } },
  }
  local env = setmetatable({
    print = sink or print,
    game = { GetService = function(_, name) return services[name] end },
    require = function() return main end,
  }, { __index = _G })
  assert(loadfile("tools/e2e/m1_metrics_probe.lua", "t", env))()
  assert(loadfile("tools/e2e/m2_load_client.lua", "t", env))()
  local function frame(time, deltaTime)
    serverTime = time
    local heartbeatDelta = deltaTime or math.min(time - previousTime, 0.5)
    previousTime = time
    heartbeat:emit(heartbeatDelta)
  end
  local function setServerTime(time)
    serverTime = time
  end
  return main.loadView, frame, heartbeat, main.metricsProbe, setServerTime
end

describe("负载客户端真实帧率", function()
  it("Studio 同机日志在世界时钟回退后仍逐帧编号，停探针后回执封口", function()
    local lines = {}
    local probe, frame = client(function(line) lines[#lines + 1] = line end)
    frame(1)
    probe.startLog()
    frame(1.1)
    frame(1.05)
    frame(1.2)
    assert.matches("clock_reversed", probe.read("volley:1:1.15"))
    assert.matches("loggedFrames=3 ", probe.stop())
    frame(1.4)
    assert.same({ "M2_FRAME 1", "M2_FRAME 2", "M2_FRAME 3" }, lines)
  end)

  it("Studio 同机日志把帧号归入服务端有效窗，保留窗内停顿，排除空窗与清场", function()
    local from_log = require("tools.e2e.m2_studio_frames")
    local log = [[
[01:00:00.000] [info/client] "M2_FRAME 1"
[01:00:00.010] [info/server] "M2_BOUND 101.5"
[01:00:00.010] [info/server] "M2_LOAD STEADY enabled=8 ramp=0"
[01:00:00.020] [info/client] "M2_FRAME 2"
[01:00:02.020] [info/client] "M2_FRAME 3"
[01:00:02.050] [info/server] "M2_BOUND 103.5"
[01:00:02.070] [info/client] "M2_FRAME 4"
[01:00:02.080] [info/client] "M2_FRAME 5"
[01:00:02.100] [info/server] "M2_BOUND 105"
[01:00:02.130] [info/client] "M2_FRAME 6"
[01:00:02.160] [info/server] "M2_BOUND 106"
[01:00:02.170] [info/client] "M2_FRAME 7"
[01:00:20.050] [info/client] "M2_FRAME 8"
]]
    local bounds = "autoAim:101.5:103.5,autoAim:105:106"
    local windows = "2.000:8:7:15:on,1.500:1:0:0:off,1.000:3:2:8:on"
    local result = assert(from_log(log:gmatch("[^\n]+"), bounds, 8, windows, 3))
    assert.matches("autoAim_count=3 ", result)
    assert.matches("autoAim_seconds=2.100000 ", result, 1, true)
    assert.matches("autoAim_fps=1.428571 ", result, 1, true)
    assert.matches("autoAim_status=ok", result)
  end)

  it("同机复算拒收合并、漏掉中段、截尾及与交火时长不符的自瞄窗", function()
    local from_log = require("tools.e2e.m2_studio_frames")
    local log = {
      '[01:00:00.000] [info/client] "M2_FRAME 1"',
      '[01:00:00.010] [info/server] "M2_BOUND 10"',
      '[01:00:00.010] [info/server] "M2_LOAD STEADY enabled=8 ramp=0"',
    }
    for i = 1, 3 do
      log[#log + 1] = string.format('[01:00:0%d.000] [info/client] "M2_FRAME %d"', i, i + 1)
      log[#log + 1] = string.format('[01:00:0%d.000] [info/server] "M2_BOUND %d"', i, i + 10)
    end
    log[#log + 1] = '[01:00:03.050] [info/client] "M2_FRAME 5"'
    local windows = "1.000:8:7:15:on,1.000:6:5:9:on,1.000:3:2:8:on"
    local function read(bounds, seconds, rows)
      return from_log(table.concat(log, "\n"):gmatch("[^\n]+"), bounds, 5, rows or windows, seconds)
    end
    local full = "autoAim:10:11,autoAim:11:12,autoAim:12:13"
    local function reject(bounds, seconds, rows)
      local result, reason = read(bounds, seconds, rows)
      assert.is_nil(result)
      assert.equal("window_mismatch", reason)
    end
    reject("autoAim:10:13", 3)
    reject("autoAim:10:11,autoAim:12:13", 3)
    reject("autoAim:10:11", 3)
    reject("autoAim:10:11", 1, "1.000:8:7:15:on")
    reject(full, 4)
    reject(full, 3, "1.000:8:7:15:on,1.001:6:5:9:on,0.999:3:2:8:on")
    reject(full, 3, "none")
    assert.matches("autoAim_status=boundary_stall", assert(read(full, 3)))
  end)

  it("Studio 同机日志拒绝掉号、尾帧丢失、缺界、跨界停顿和时钟回退", function()
    local from_log = require("tools.e2e.m2_studio_frames")
    local log = [[
[01:00:00.000] [info/client] "M2_FRAME 1"
[01:00:00.010] [info/server] "M2_BOUND 10"
[01:00:01.000] [info/client] "M2_FRAME 2"
[01:00:01.050] [info/server] "M2_BOUND 11"
[01:00:01.100] [info/client] "M2_FRAME 3"
]]
    local function missing(input, expected, reason)
      local result, failure = from_log(input:gmatch("[^\n]+"), "volley:10:11", expected)
      assert.is_nil(result)
      assert.equal(reason, failure)
    end
    missing(log:gsub("FRAME 2", "FRAME 3"), 3, "missing_frames")
    missing(log, 4, "missing_frames")
    missing(log:gsub("BOUND 11", "BOUND 12"), 3, "missing_bounds")
    local stall = assert(from_log(log:gmatch("[^\n]+"), "volley:10:11", 3))
    assert.matches("volley_status=boundary_stall", stall)
    assert.is_nil(stall:match("volley_fps="))
    local regressed = log:gsub("01:00:01%.100", "01:00:00.800")
    local reversed = assert(from_log(regressed:gmatch("[^\n]+"), "volley:10:11", 3))
    assert.matches("volley_status=clock_reversed", reversed)
    assert.is_nil(reversed:match("volley_fps="))
  end)

  it("延迟到清场后读取仍按航行、齐射和有效自瞄窗计帧，剔除错峰、空窗与恢复等待", function()
    local probe, frame, heartbeat, metrics = client()
    for tick = 1, 12 do frame(tick / 4) end
    metrics.split()
    for tick = 13, 16 do frame(tick / 4) end
    for _, at in ipairs({ 4.5, 6.5, 7, 8, 9, 10, 10.5, 11, 11.5, 12, 12.5, 13 }) do frame(at) end
    local bounds = "sailing:1:2,volley:2:3,autoAim:4:7,autoAim:10:13"
    for tick = 1, 200 do frame(13 + tick / 20) end
    local mixed = metrics.split()
    assert.matches("sample_count=216.", mixed, 1, true)
    assert.matches("duration_s=20.000000", mixed, 1, true)
    metrics.stop()
    local line = probe.read(bounds)
    assert.matches("sailing_count=4 ", line, 1, true)
    assert.matches("volley_count=4 ", line, 1, true)
    assert.matches("autoAim_count=9 ", line, 1, true)
    assert.matches("autoAim_seconds=6.000000", line, 1, true)
    assert.matches("autoAim_fps=1.500000", line, 1, true)
    assert.matches("autoAim_status=ok", line, 1, true)
    assert.matches("cleaned=true", probe.stop(), 1, true)
    assert.equal(0, heartbeat:listener_count())
  end)

  it("跨界卡顿、缺帧或缺少右侧采样都不发布自瞄帧率，其他阶段独立", function()
    local probe, frame = client()
    for tick = 1, 12 do frame(tick / 4) end
    frame(5)
    frame(5.25)
    frame(5.5)
    frame(8)
    local function missing(bounds, status)
      local line = probe.read("sailing:1:2,volley:2:3," .. bounds)
      assert.matches("volley_fps=4.000000", line, 1, true)
      assert.matches("autoAim_status=" .. status, line, 1, true)
      assert.is_nil(line:find("autoAim_fps=", 1, true))
    end
    missing("autoAim:4:5.5", "boundary_stall")
    missing("autoAim:5:7", "boundary_stall")
    missing("autoAim:5:5.5,autoAim:6:7", "no_frames")
    missing("autoAim:5:9", "uncovered")
    assert.is_nil(probe.read():find("_fps=", 1, true))
  end)

  it("相邻同 phase 窗独立判定，长帧不能靠拼接跨过窗界", function()
    local probe, frame = client()
    for _, at in ipairs({ 3.9, 4.1, 4.5, 5, 9, 9.5, 9.9, 10.1 }) do frame(at) end
    local line = probe.read("autoAim:4:7,autoAim:7:10")
    assert.matches("autoAim_count=6 ", line, 1, true)
    assert.matches("autoAim_seconds=6.000000", line, 1, true)
    assert.matches("autoAim_status=boundary_stall", line, 1, true)
    assert.is_nil(line:find("autoAim_fps=", 1, true))
  end)

  it("相邻 autoAim 中间整窗无帧时不发布阶段 FPS，累计仍计各窗可信帧", function()
    local probe, frame = client()
    for _, at in ipairs({ 3.9, 4.1, 4.5, 5, 6.9, 7, 10.1, 10.5, 11, 12, 13, 13.1 }) do frame(at) end
    local line = probe.read("autoAim:4:7,autoAim:7:10,autoAim:10:13")
    assert.matches("autoAim_count=10 ", line, 1, true)
    assert.matches("autoAim_seconds=9.000000", line, 1, true)
    assert.matches("autoAim_status=no_frames", line, 1, true)
    assert.is_nil(line:find("autoAim_fps=", 1, true))
  end)

  it("右端同值未严格越过时只返回临时 uncovered，越过后的 FPS 与终局结果冻结", function()
    local probe, frame = client()
    for _, at in ipairs({ 1, 1.5, 2 }) do frame(at) end
    local early = probe.read("autoAim:1:2")
    assert.matches("autoAim_count=2 ", early, 1, true)
    assert.matches("autoAim_status=uncovered", early, 1, true)
    assert.is_nil(early:find("autoAim_fps=", 1, true))
    frame(2)
    local duplicate = probe.read("autoAim:1:2")
    assert.matches("autoAim_count=3 ", duplicate, 1, true)
    assert.matches("autoAim_status=uncovered", duplicate, 1, true)
    assert.is_nil(duplicate:find("autoAim_fps=", 1, true))
    frame(2.25)
    local completed = probe.read("autoAim:1:2")
    assert.matches("autoAim_count=3 ", completed, 1, true)
    assert.matches("autoAim_seconds=1.000000", completed, 1, true)
    assert.matches("autoAim_fps=3.000000", completed, 1, true)
    assert.matches("autoAim_status=ok", completed, 1, true)
    frame(2.5)
    local stable = probe.read("autoAim:1:2")
    assert.matches("autoAim_count=3 ", stable, 1, true)
    assert.matches("autoAim_fps=3.000000", stable, 1, true)
    assert.matches("autoAim_status=ok", stable, 1, true)
    frame(0.5, 0.016)
    local frozenAfterRollback = probe.read("autoAim:1:2")
    assert.matches("autoAim_count=3 ", frozenAfterRollback, 1, true)
    assert.matches("autoAim_fps=3.000000", frozenAfterRollback, 1, true)
    assert.matches("autoAim_status=ok", frozenAfterRollback, 1, true)
  end)

  it("读取时采样服务端时钟检测未经过 Heartbeat 的回退，且不追加伪帧", function()
    local probe, frame, _, _, setServerTime = client()
    for tick = 1, 20 do frame(tick / 4) end
    setServerTime(4.125)
    local rolledBack = probe.read("autoAim:4:4.75")
    assert.matches("autoAim_count=3 ", rolledBack, 1, true)
    assert.matches("autoAim_seconds=0.750000", rolledBack, 1, true)
    assert.matches("autoAim_status=clock_reversed", rolledBack, 1, true)
    assert.is_nil(rolledBack:find("autoAim_fps=", 1, true))

    local probe2, frame2, _, _, setServerTime2 = client()
    for tick = 1, 12 do frame2(tick / 4) end
    setServerTime2(3.5)
    local frozen = probe2.read("autoAim:0.5:1.5")
    assert.matches("autoAim_fps=4.000000", frozen, 1, true)
    assert.matches("autoAim_status=ok", frozen, 1, true)
    setServerTime2(3.25)
    local readRollback = probe2.read("autoAim:1.5:2.5")
    assert.matches("autoAim_count=4 ", readRollback, 1, true)
    assert.matches("autoAim_status=clock_reversed", readRollback, 1, true)
    assert.is_nil(readRollback:find("autoAim_fps=", 1, true))
  end)

  it("单窗边界错误按全局优先级合并，no_frames 仍优先于 uncovered 和 boundary_stall", function()
    local probe, frame = client()
    frame(0)
    frame(2)
    local early = probe.read("autoAim:0.6:3")
    assert.matches("autoAim_count=1 ", early, 1, true)
    assert.matches("autoAim_status=uncovered", early, 1, true)
    assert.is_nil(early:find("autoAim_fps=", 1, true))
    frame(4)
    local terminal = probe.read("autoAim:0.6:3")
    assert.matches("autoAim_count=1 ", terminal, 1, true)
    assert.matches("autoAim_status=boundary_stall", terminal, 1, true)
    assert.is_nil(terminal:find("autoAim_fps=", 1, true))
    local noFrames = probe.read("volley:0.6:1.5")
    assert.matches("volley_count=0 ", noFrames, 1, true)
    assert.matches("volley_status=no_frames", noFrames, 1, true)
    assert.is_nil(noFrames:find("volley_fps=", 1, true))
  end)

  it("首次判定后旧窗冻结，服务端时钟回退时 Heartbeat dt 仍为正", function()
    local probe, frame, _, metrics = client()
    for tick = 1, 20 do frame(tick / 4) end
    local bounds = "autoAim:0.5:1.5"
    local function assert_window(line)
      assert.matches("autoAim_count=4 ", line, 1, true)
      assert.matches("autoAim_seconds=1.000000", line, 1, true)
      assert.matches("autoAim_fps=4.000000", line, 1, true)
      assert.matches("autoAim_status=ok", line, 1, true)
    end
    assert_window(probe.read(bounds))
    metrics.split()
    frame(0.5, 0.016)
    local rollbackMetrics = metrics.split()
    assert.matches("sample_count=1.000000 ", rollbackMetrics, 1, true)
    assert.matches("frame_time_s=0.016000", rollbackMetrics, 1, true)
    assert_window(probe.read(bounds))
    probe.stop()
    for _ = 1, 3 do assert_window(probe.read(bounds)) end
  end)

  it("回退后首次观察的数值重叠窗仍标 clock_reversed，已冻结 span 保持原结果", function()
    local probe, frame = client()
    for tick = 15, 22 do frame(tick / 4) end
    local frozenBounds = "sailing:4.5:5.25"
    local before = probe.read(frozenBounds)
    assert.matches("sailing_count=3 ", before, 1, true)
    assert.matches("sailing_seconds=0.750000", before, 1, true)
    assert.matches("sailing_fps=4.000000", before, 1, true)
    assert.matches("sailing_status=ok", before, 1, true)
    frame(4.25, 0.016)
    local newWindow = probe.read("autoAim:4.5:5.25")
    assert.matches("autoAim_count=3 ", newWindow, 1, true)
    assert.matches("autoAim_status=clock_reversed", newWindow, 1, true)
    assert.is_nil(newWindow:find("autoAim_fps=", 1, true))
    local sameSpan = probe.read(frozenBounds)
    assert.matches("sailing_count=3 ", sameSpan, 1, true)
    assert.matches("sailing_fps=4.000000", sameSpan, 1, true)
    assert.matches("sailing_status=ok", sameSpan, 1, true)
    local combined = probe.read("sailing:4.5:5.25,sailing:5.25:5.5")
    assert.matches("sailing_count=4 ", combined, 1, true)
    assert.matches("sailing_seconds=1.000000", combined, 1, true)
    assert.matches("sailing_status=clock_reversed", combined, 1, true)
    assert.is_nil(combined:find("sailing_fps=", 1, true))
    assert.matches("sailing_fps=4.000000", probe.read(frozenBounds), 1, true)
  end)

  it("回退落在窗内、跨回退或回退后的窗均标 clock_reversed，新区段覆盖也不补帧", function()
    local probe, frame = client()
    for tick = 1, 20 do frame(tick / 4) end
    for _, at in ipairs({ 1, 1.5, 2, 2.5, 3, 3.5, 4, 4.5, 5, 5.5, 6, 6.5, 7, 7.5, 8 }) do
      frame(at, 0.016)
    end
    local inside = probe.read("sailing:4:5.5")
    assert.matches("sailing_count=4 ", inside, 1, true)
    assert.matches("sailing_seconds=1.500000", inside, 1, true)
    assert.matches("sailing_status=clock_reversed", inside, 1, true)
    assert.is_nil(inside:find("sailing_fps=", 1, true))
    local crossing = probe.read("volley:2:6")
    assert.matches("volley_count=12 ", crossing, 1, true)
    assert.matches("volley_seconds=4.000000", crossing, 1, true)
    assert.matches("volley_status=clock_reversed", crossing, 1, true)
    assert.is_nil(crossing:find("volley_fps=", 1, true))
    local after = probe.read("autoAim:6:7")
    assert.matches("autoAim_count=0 ", after, 1, true)
    assert.matches("autoAim_seconds=1.000000", after, 1, true)
    assert.matches("autoAim_status=clock_reversed", after, 1, true)
    assert.is_nil(after:find("autoAim_fps=", 1, true))
    for _, at in ipairs({ 0.5, 1, 2 }) do frame(at, 0.016) end
    local repeated = probe.read("autoAim:6:7")
    assert.matches("autoAim_count=0 ", repeated, 1, true)
    assert.matches("autoAim_status=clock_reversed", repeated, 1, true)
    assert.is_nil(repeated:find("autoAim_fps=", 1, true))
  end)

  it("回退后新窗缺右侧且旧段数值落窗内时保持无 FPS", function()
    local probe, frame = client()
    for tick = 1, 32 do frame(tick / 4) end
    for _, at in ipairs({ 5, 5.5, 6, 6.5, 7 }) do frame(at, 0.016) end
    local line = probe.read("autoAim:6.5:8.5")
    assert.matches("autoAim_count=6 ", line, 1, true)
    assert.matches("autoAim_seconds=2.000000", line, 1, true)
    assert.matches("autoAim_status=clock_reversed", line, 1, true)
    assert.is_nil(line:find("autoAim_fps=", 1, true))
  end)

  it("新增窗外样本与窗外回退不改变已终局冻结的 uncovered、no_frames 和 boundary_stall", function()
    local probe, frame = client()
    for _, at in ipairs({ 1, 2, 2.2, 3.5, 4 }) do frame(at) end
    local function assert_missing()
      local uncovered = probe.read("sailing:0.5:1.5")
      assert.matches("sailing_count=1 ", uncovered, 1, true)
      assert.matches("sailing_status=uncovered", uncovered, 1, true)
      assert.is_nil(uncovered:find("sailing_fps=", 1, true))
      local stall = probe.read("autoAim:2.1:3")
      assert.matches("autoAim_count=1 ", stall, 1, true)
      assert.matches("autoAim_status=boundary_stall", stall, 1, true)
      assert.is_nil(stall:find("autoAim_fps=", 1, true))
      local noFrames = probe.read("volley:2.3:2.8")
      assert.matches("volley_count=0 ", noFrames, 1, true)
      assert.matches("volley_status=no_frames", noFrames, 1, true)
      assert.is_nil(noFrames:find("volley_fps=", 1, true))
    end
    assert_missing()
    frame(5)
    assert_missing()
    for _, at in ipairs({ 0.5, 2.4, 2.5, 2.6 }) do frame(at, 0.016) end
    assert_missing()
  end)

  it("半开窗与单窗正常、缺帧、长帧、覆盖缺口语义保持不变", function()
    local probe, frame = client()
    for _, at in ipairs({ 0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.25, 2.5, 2.75, 3.5, 3.75, 4 }) do
      frame(at)
    end
    local halfOpen = probe.read("sailing:2:2.5")
    assert.matches("sailing_count=2 ", halfOpen, 1, true)
    assert.matches("sailing_seconds=0.500000", halfOpen, 1, true)
    assert.matches("sailing_fps=4.000000", halfOpen, 1, true)
    assert.matches("sailing_status=ok", halfOpen, 1, true)
    local noFrames = probe.read("volley:3:3.4")
    assert.matches("volley_count=0 ", noFrames, 1, true)
    assert.matches("volley_status=no_frames", noFrames, 1, true)
    assert.is_nil(noFrames:find("volley_fps=", 1, true))
    local stall = probe.read("autoAim:2.6:3")
    assert.matches("autoAim_count=1 ", stall, 1, true)
    assert.matches("autoAim_status=boundary_stall", stall, 1, true)
    assert.is_nil(stall:find("autoAim_fps=", 1, true))
    local uncovered = probe.read("autoAim:3.6:4.5")
    assert.matches("autoAim_count=2 ", uncovered, 1, true)
    assert.matches("autoAim_status=uncovered", uncovered, 1, true)
    assert.is_nil(uncovered:find("autoAim_fps=", 1, true))
    local mixed = probe.read("autoAim:2:2.5,autoAim:3.6:4.5")
    assert.matches("autoAim_count=4 ", mixed, 1, true)
    assert.matches("autoAim_seconds=1.400000", mixed, 1, true)
    assert.matches("autoAim_status=uncovered", mixed, 1, true)
    assert.is_nil(mixed:find("autoAim_fps=", 1, true))
  end)

  it("回退后已冻结旧窗保留原状态，新观察 span 的 clock_reversed 优先", function()
    local probe, frame = client()
    for _, at in ipairs({ 0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.25, 2.5, 2.75, 3.5, 4 }) do frame(at) end
    local function assert_old_windows()
      local noFrames = probe.read("volley:3:3.4")
      assert.matches("volley_count=0 ", noFrames, 1, true)
      assert.matches("volley_status=no_frames", noFrames, 1, true)
      assert.is_nil(noFrames:find("volley_fps=", 1, true))
      local stall = probe.read("autoAim:2.6:3")
      assert.matches("autoAim_count=1 ", stall, 1, true)
      assert.matches("autoAim_status=boundary_stall", stall, 1, true)
      assert.is_nil(stall:find("autoAim_fps=", 1, true))
    end
    assert_old_windows()
    frame(2, 0.016)
    assert_old_windows()
    local mixed = probe.read("autoAim:2.6:3,autoAim:3.1:3.4,autoAim:4.5:5.5")
    assert.matches("autoAim_count=1 ", mixed, 1, true)
    assert.matches("autoAim_seconds=1.700000", mixed, 1, true)
    assert.matches("autoAim_status=clock_reversed", mixed, 1, true)
    assert.is_nil(mixed:find("autoAim_fps=", 1, true))
  end)

  it("MAX_FRAMES 满后以最后观察值检测 160 到 150 的首次回退且不追加可信帧", function()
    local probe, frame = client()
    local maxFrames = 131072
    for _ = 1, maxFrames do frame(140) end
    frame(160)
    local pending = probe.read("autoAim:140:160")
    assert.matches("autoAim_count=0 ", pending, 1, true)
    assert.matches("autoAim_status=uncovered", pending, 1, true)
    assert.is_nil(pending:find("autoAim_fps=", 1, true))
    frame(150, 0.016)
    local reversed = probe.read("autoAim:140:160")
    assert.matches("autoAim_count=0 ", reversed, 1, true)
    assert.matches("autoAim_status=clock_reversed", reversed, 1, true)
    assert.is_nil(reversed:find("autoAim_fps=", 1, true))
  end)

  it("报告按服务端回执传窗，兼容旧回执，缺证时保留计数并将真实 FPS 留空", function()
    local script = [[
      $ErrorActionPreference = 'Stop';
      . ./tools/e2e/m2_load.ps1;
      $report = @{runtime = @{client = @{run = 'client'}}};
      function Read-ProbeFields($line) { return $line }
      function Invoke-M2Query($platform, $code) {
        if ($sample.frameBounds -and !$code.Contains($sample.frameBounds)) { throw 'bounds' }
        return $view;
      }
      $sample = @{frameBounds = 'sailing:1:2,volley:2:3,autoAim:4:7'};
      $view = @{run='client'; sailing_status='ok'; sailing_seconds='1.000000'; sailing_count='4'; sailing_fps='4.000000';
        autoAim_status='boundary_stall'; autoAim_count='2'; autoAim_seconds='3.000000'};
      Read-M2View -Sample $sample | Out-Null;
      $windows = $report.loadFrameWindows;
      if ($windows.sailing.real_fps -isnot [double] -or $windows.sailing.real_fps -ne 4) { throw 'sailing' }
      if ($windows.volley.status -ne 'missing_receipt') { throw 'volley' }
      if ($windows.autoAim.status -ne 'boundary_stall' -or $windows.autoAim.sample_count -ne 2 -or
          $null -ne $windows.autoAim.real_fps) { throw 'stall' }
      $view = @{run='client'; autoAim_status='ok'; autoAim_seconds='3.000000'};
      Read-M2View -Sample $sample | Out-Null;
      $partial = $report.loadFrameWindows.autoAim;
      if ($partial.status -ne 'missing_receipt' -or $null -ne $partial.real_fps) { throw 'partial' }
      $sample = @{windows = '3.000:8:8:100:on'};
      $view = @{run='client'};
      Read-M2View -Sample $sample | Out-Null;
      if ($report.loadFrameWindows.autoAim.status -ne 'missing_bounds') { throw 'legacy' }
    ]]
    local code, out = seam.capture({ argv = { "pwsh", "-NoProfile", "-Command", (script:gsub("\n", " ")) } })
    assert.equal(0, code, out)
  end)

  it("服务端只核对到自瞄命中时不能作为首轮齐射回执", function()
    local script = [[
      $ErrorActionPreference = 'Stop';
      . ./tools/e2e/m2_load.ps1;
      $report = @{c3 = @{}};
      function Read-M2Load { return @{matched='true'; autoMatched='true'; volleyMatched='false'} }
      $rejected = $false;
      try { Confirm-M2VolleyHit 'salvo:1:shot:3' } catch { $rejected = $true }
      if (!$rejected) { throw 'auto-only' }
      function Read-M2Load { return @{matched='true'; autoMatched='false'; volleyMatched='true'} }
      Confirm-M2VolleyHit 'salvo:2:shot:4';
      if ($report.c3.volleyHit -ne 'salvo:2:shot:4') { throw 'missing volley receipt' }
    ]]
    local code, out = seam.capture({ argv = { "pwsh", "-NoProfile", "-Command", (script:gsub("\n", " ")) } })
    assert.equal(0, code, out)
  end)

  it("Studio 同机日志轮转时只拼接目标会话，缺少该局起点交给 CLI 判缺证", function()
    local script = [[
      $ErrorActionPreference = 'Stop';
      . ./tools/e2e/m2_load.ps1;
      $OutDir = [IO.Directory]::CreateTempSubdirectory('m2-session-').FullName;
      $path = Join-Path $OutDir 'editor.log';
      $start = '[10:00:00.005] [info/editor] playtest start, id=test123';
      $stop = '[10:00:02.905] [info/client] playtest stop, id=test123';
      try {
        $stop | Set-Content -LiteralPath $path;
        if ((Resolve-M2SessionLog $path 'test123') -ne $path) { throw 'invented archive' }
        @('previous', $start, 'first') | Set-Content -LiteralPath "$path.old";
        if ((Resolve-M2SessionLog $path 'other') -ne $path) { throw 'wrong session' }
        $target = Resolve-M2SessionLog $path 'test123';
        $lines = Get-Content -LiteralPath $target;
        if ($lines.Count -ne 3 -or $lines[0] -ne $start -or $lines[1] -ne 'first' -or $lines[2] -ne $stop) {
          throw 'wrong bounds'
        }
        if ((Get-Content -LiteralPath $path) -ne $stop) { throw 'changed live log' }
        @($stop, '[10:00:03.005] [info/editor] playtest start, id=next') | Set-Content -LiteralPath $path;
        $target = Resolve-M2SessionLog $path 'test123';
        if ((Get-Content -LiteralPath $target -Tail 1) -ne $stop) { throw 'mixed next session' }
        @($start, $stop) | Set-Content -LiteralPath $path;
        if ((Resolve-M2SessionLog $path 'test123') -ne $path) { throw 'duplicated start' }
      } finally {
        if ((Split-Path $OutDir -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('/','\') -and
            (Split-Path $OutDir -Leaf) -like 'm2-session-*') {
          Remove-Item -LiteralPath $OutDir -Recurse -Force
        }
      }
    ]]
    local code, out = seam.capture({ argv = { "pwsh", "-NoProfile", "-Command", (script:gsub("\n", " ")) } })
    assert.equal(0, code, out)
  end)

  it("满阶压测任一阶段缺证时保留具体原因，不能报整局通过", function()
    local script = [[
      $ErrorActionPreference = 'Stop';
      . ./tools/e2e/m2_load.ps1;
      $report = @{c3 = @{passed = $true}; loadFrameWindows = Get-M2FrameWindows};
      $FullTier = $false;
      Assert-M2FrameWindows;
      $FullTier = $true;
      foreach ($phase in 'sailing','volley','autoAim') {
        $window = $report.loadFrameWindows[$phase];
        foreach ($reason in 'missing_bounds','uncovered','clock_reversed','boundary_stall','no_frames') {
          $window.status = $reason;
          $report.c3.passed = $true;
          try { Assert-M2FrameWindows; throw 'unexpected pass' } catch {
            if ($_.Exception.Message -notmatch $phase -or $_.Exception.Message -notmatch $reason -or
                $report.c3.passed) { throw }
          }
        }
        $window.status = 'ok';
        $window.real_fps = 1.5;
      }
      $report.c3.passed = $true;
      Assert-M2FrameWindows;
      if (!$report.c3.passed) { throw 'valid' }
      exit 0
    ]]
    local code, out = seam.capture({ argv = { "pwsh", "-NoProfile", "-Command", (script:gsub("\n", " ")) } })
    assert.equal(0, code, out)
  end)

  it("操船来源按实际生效的输入区分摇杆与键盘，松手后仍可回读原序号", function()
    local mapper = assert(loadfile("client/rules/input_mapper.lua"))()
    local state = mapper.new()
    mapper.bind_ship(state, "entry", "voyage", 1)
    local main = { runtime = { syncState = {} }, shipPresentation = { state = { mapper = state } } }
    local run = {
      IsStudio = function() return true end, IsClient = function() return true end, IsServer = function() return false end,
    }
    local env = setmetatable({
      game = { GetService = function(_, name) if name == "RunService" then return run end end },
      require = function(name)
        if name == "client.main" then return main end
        if name == "client.rules.input_mapper" then return mapper end
        return require(name)
      end,
    }, { __index = _G })
    assert(loadfile("tools/e2e/m1_helm_probe.lua", "t", env))()
    local raw = { cameraForward = { x = 0, z = 1 }, keys = { forward = true, backward = false } }
    raw.joystick = { x = 0.8, y = 0.6, length = 1 }
    local first = mapper.sample(state, raw, 1)
    assert.near(-0.8, first.message.dirX, 0.000001)
    assert.matches("inputSeq=1 key=none", main.m1Helm.read())
    raw.joystick = { x = 0, y = 1, length = 0.5 }
    mapper.sample(state, raw, 2)
    assert.matches("inputSeq=2 key=none", main.m1Helm.read())
    raw.joystick = { x = 0, y = 0, length = 0 }
    mapper.sample(state, raw, 3)
    raw.keys = {}
    assert.is_true(mapper.sample(state, raw, 4).message.isStop)
    assert.matches("inputSeq=3 key=W", main.m1Helm.read())
    raw.keys = { backward = true, forward = false }
    mapper.sample(state, raw, 5)
    assert.matches("inputSeq=5 key=S", main.m1Helm.read())
    raw.joystick = { x = 0, y = 0, length = 1 }
    mapper.sample(state, raw, 6)
    assert.matches("inputSeq=6 key=S", main.m1Helm.read())
    raw.joystick = { x = 0, y = -1 }
    mapper.sample(state, raw, 7)
    assert.matches("inputSeq=7 key=none", main.m1Helm.read())
    main.m1Helm.stop()
  end)

  it("持续交火操船只认按键方向正确、仍在交火且双端船位一致的回执", function()
    local script = [[
      $ErrorActionPreference = 'Stop';
      . ./tools/e2e/m2_load.ps1;
      $before = @{playerX = 120; playerZ = 67; steadySeconds = 15; autoHits = 123};
      $after = @{playerX = 116; playerZ = 67; steadySeconds = 18; autoHits = 135; phase = 'firing'};
      $client = @{x = 116; z = 67};
      $helm = @{inputSeq = 11; key = 'W'; forwardX = -1; forwardZ = 0};
      $script:pressed = $false;
      function Read-M2Helm {
        if (!$script:pressed) { return @{inputSeq = 10} }
        $script:pressed = $false;
        return $helm;
      }
      function Send-ShipInput($key, $millis) {
        if ($key -notin 'W','S' -or $millis -ne 350) { throw 'input' }
        $script:pressed = $true;
      }
      function Read-M2Load { return $after }
      function Read-ShipPose($platform) { if ($platform -ne 'client') { throw 'platform' } return $client }
      function Wait-Duel($predicate, $reason) {
        $sample = & $predicate;
        if (!$sample) { throw $reason }
        return $sample;
      }
      $result = Invoke-M2Steering W $before;
      if ($result.beforeX -ne 120 -or $result.afterX -ne 116 -or $result.clientX -ne 116 -or
          $result.steadySeconds -ne 15 -or $result.autoHits -ne 135) { throw 'incomplete receipt' }
      $helm.forwardX = 0.6; $helm.forwardZ = 0.8;
      $after.playerX = $client.x = 123; $after.playerZ = $client.z = 71;
      $result = Invoke-M2Steering W $before;
      if ($result.inputSeq -ne 11 -or $result.alongMeters -ne 5) { throw 'camera forward' }
      $helm.key = 'S';
      $after.playerX = $client.x = 117; $after.playerZ = $client.z = 63;
      $result = Invoke-M2Steering S $before;
      if ($result.alongMeters -ne 5) { throw 'camera reverse' }
      $after.playerZ = 67; $helm.forwardX = -1; $helm.forwardZ = 0;
      foreach ($fault in 'position','direction','lateral','stale','wrongKey','stopped') {
        $helm.key = 'W'; $helm.inputSeq = 11;
        $after.playerX = $client.x = 116;
        if ($fault -eq 'position') { $client.z = 68 } else { $client.z = 67 }
        if ($fault -eq 'direction') { $after.playerX = $client.x = 124 }
        if ($fault -eq 'lateral') { $after.playerX = $client.x = 120; $after.playerZ = $client.z = 70 }
        if ($fault -eq 'stale') { $helm.inputSeq = 10 }
        if ($fault -eq 'wrongKey') { $helm.key = 'S' }
        if ($fault -eq 'stopped') { $after.phase = 'stopped' }
        try { Invoke-M2Steering W $before; throw 'unexpected pass' } catch {
          if ($_.Exception.Message -notmatch '操船') { throw }
        }
        $after.playerZ = 67;
        $script:pressed = $false;
      }
      exit 0
    ]]
    local code, out = seam.capture({ argv = { "pwsh", "-NoProfile", "-Command", (script:gsub("\n", " ")) } })
    assert.equal(0, code, out)
  end)

  it("持久负载门禁允许冷启动超额，拒绝稳态超额或缺少稳态回执", function()
    local script = [=[
      $ErrorActionPreference = 'Stop';
      . ./tools/e2e/m2_load.ps1;
      $Persistent = $true;
      function Save-Report { $report.saved = $true }
      $report = @{c3 = @{passed = $true}; readStats = @{
        budget = @{limit = 100; windowSeconds = 60; withinLimit = $false};
        periods = @{coldStart = @{rolling60sPeakReads = 160; withinLimit = $false};
          steady = @{fixed60sPeakReads = 80; rolling60sPeakReads = 100; withinLimit = $true}}
      }};
      Assert-M2SteadyReadBudget;
      if (!$report.c3.passed) { throw 'cold start blocked' }
      $report.readStats.periods.steady = @{fixed60sPeakReads = 80; rolling60sPeakReads = 101; withinLimit = $false};
      $report.readBudgetFailureCode = $null;
      $threw = $false;
      $message = '';
      try { Assert-M2SteadyReadBudget } catch {
        $threw = $true;
        $message = [string]$_.Exception.Message;
      }
      if (!$threw -or $report.readBudgetFailureCode -ne 'steady_read_limit_exceeded' -or
          $message -notmatch '101.*100' -or $report.c3.passed -or !$report.saved) {
        throw 'steady gate result missing'
      }
      foreach ($fault in @(
        @{fixed60sPeakReads = 100; rolling60sPeakReads = 101; withinLimit = $true},
        @{fixed60sPeakReads = 101; rolling60sPeakReads = 100; withinLimit = $true},
        @{fixed60sPeakReads = 100; rolling60sPeakReads = 99; withinLimit = $false},
        @{fixed60sPeakReads = 100; rolling60sPeakReads = 99; withinLimit = 'true'},
        @{fixed60sPeakReads = 0; withinLimit = $true},
        @{rolling60sPeakReads = 0; withinLimit = $true},
        @{fixed60sPeakReads = -1; rolling60sPeakReads = 80; withinLimit = $true},
        @{fixed60sPeakReads = 1.5; rolling60sPeakReads = 80; withinLimit = $true},
        @{fixed60sPeakReads = 0; rolling60sPeakReads = '80'; withinLimit = $true}
      )) {
        $report.readStats.periods.steady = $fault;
        $report.c3.passed = $true;
        $report.saved = $false;
        $report.readBudgetFailureCode = $null;
        $threw = $false;
        try { Assert-M2SteadyReadBudget } catch { $threw = $true }
        if (!$threw -or $report.c3.passed -or !$report.saved -or !$report.readBudgetFailureCode) {
          throw 'invalid receipt passed'
        }
      }
      $report.readStats.periods.steady = $null;
      $report.readStatsError = 'receipt-sentinel';
      $report.c3.passed = $true;
      $report.saved = $false;
      $report.readBudgetFailureCode = $null;
      $missingPrefix = -join ([char[]]@(0x7F3A,0x5C11,0x7A33,0x6001,0x8BFB,0x9884,0x7B97,0x56DE,0x6267));
      $threw = $false;
      $message = '';
      try { Assert-M2SteadyReadBudget } catch {
        $threw = $true;
        $message = [string]$_.Exception.Message;
      }
      if (!$threw -or $report.readBudgetFailureCode -ne 'missing_steady_receipt' -or
          $message -cne "$missingPrefix receipt-sentinel" -or $report.c3.passed -or !$report.saved) {
        throw 'missing receipt gate'
      }
      exit 0
    ]=]
    local code, out = seam.capture({ argv = { "pwsh", "-NoProfile", "-Command", (script:gsub("\n", " ")) } })
    assert.equal(0, code, out)
  end)

  it("清场和读预算采集失败时保留原始异常，能读取时仍保存失败现场的预算", function()
    local script = [[
      $ErrorActionPreference = 'Stop';
      . ./tools/e2e/m2_load.ps1;
      $Scenario = 'Load32';
      function Start-C3Helm {}
      function Move-C3Ship {}
      function Read-DuelProbe {}
      function Read-M1Metrics {}
      function Read-M2View { throw 'view-failure' }
      function Save-Report { $report.saved = $true }
      function Read-M2Load($command) { return @{phase = 'formed'} }
      function Wait-Duel($predicate, $message, $seconds) {
        $report.duelCalls++;
        if ($report.duelCalls -eq 1) { throw 'load-failure' }
        throw 'cleanup-failure'
      }
      function Read-M2LoadStats {
        $report.collects++;
        if ($rejectStats) { throw 'stats-failure' }
        $report.readStats = @{totalReads = 137};
      }
      foreach ($rejectStats in $false, $true) {
        $report = @{phase = 'load'; collects = 0; duelCalls = 0};
        try { Invoke-M2Load; throw 'expected failure' } catch {
          if ($_.Exception.Message -ne 'load-failure') { throw 'outer failure mismatch' }
        }
        if (!$report.loadFailure -or $report.loadFailure.error -notmatch 'load-failure') {
          throw 'missing load failure'
        }
        if ($report.loadCleanupFailure -notmatch 'cleanup-failure') {
          throw 'missing cleanup failure'
        }
        if (!$report.saved -or $report.collects -ne 1 -or !$report.loadViewStopFailure) {
          throw 'missing failure receipt'
        }
        if ($rejectStats -and $report.readStatsError -ne 'stats-failure') { throw 'missing read error' }
        if (!$rejectStats -and $report.readStats.totalReads -ne 137) { throw 'missing read stats' }
      };
      exit 0
    ]]
    local code, out = seam.capture({ argv = { "pwsh", "-NoProfile", "-Command", (script:gsub("\n", " ")) } })
    assert.equal(0, code, out)
  end)
end)
