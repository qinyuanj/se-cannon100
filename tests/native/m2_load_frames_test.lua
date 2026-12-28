local signal = require("tests.support.ordered_signal")
local seam = require("tools.seam")

local function client()
  local heartbeat, at = signal(), 0
  local services = {
    RunService = { IsStudio = function() return true end, IsClient = function() return true end, Heartbeat = heartbeat },
    World = { GetServerTime = function() return at end },
    ProfileService = {},
  }
  local main = {
    runtime = { banner = { runId = "client" }, hooks = {} },
    combatHud = { vfx = { get_debug = function()
      return {
        activeProjectileCount = 0, activeEffectCount = 0, activeFloatCount = 0, nearbyHpBars = 0,
        idleCannon = 0, idleTorpedo = 0, wakeEffectCount = 0, shieldEffectCount = 0,
        stats = { spawnedProjectiles = 0, removedProjectiles = 0, damageTexts = 0,
          impacts = 0, duplicateHitsIgnored = 0, sinkSounds = 0 },
      }
    end } },
  }
  local env = setmetatable({
    game = { GetService = function(_, name) return services[name] end },
    require = function() return main end,
  }, { __index = _G })
  assert(loadfile("tools/e2e/m1_metrics_probe.lua", "t", env))()
  assert(loadfile("tools/e2e/m2_load_client.lua", "t", env))()
  local function frame(time)
    local dt = math.min(time - at, 0.5)
    at = time
    heartbeat:emit(dt)
  end
  return main.loadView, frame, heartbeat, main.metricsProbe
end

describe("负载客户端真实帧率", function()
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
    frame(7.5)
    local completed = probe.read("autoAim:5:5.5")
    assert.matches("autoAim_fps=4.000000", completed, 1, true)
    assert.matches("autoAim_status=ok", completed, 1, true)
  end)

  it("两个相邻有效窗之间的长卡按整段实秒计帧，真实空档仍分别检查边界", function()
    local probe, frame = client()
    for _, at in ipairs({ 3.9, 4.1, 4.5, 5, 9, 9.5, 9.9, 10.1 }) do frame(at) end
    local line = probe.read("autoAim:4:7,autoAim:7:10")
    assert.matches("autoAim_status=ok", line, 1, true)
    assert.matches("autoAim_count=6 ", line, 1, true)
    assert.matches("autoAim_seconds=6.000000", line, 1, true)
    assert.matches("autoAim_fps=1.000000", line, 1, true)
    local gap = probe.read("autoAim:4:7,autoAim:7.001:10")
    assert.matches("autoAim_status=boundary_stall", gap, 1, true)
    assert.is_nil(gap:find("autoAim_fps=", 1, true))
  end)

  it("时钟回退后继续采样，回退前已完成窗和回退后的新窗分别有效", function()
    local probe, frame = client()
    for tick = 1, 20 do frame(tick / 4) end
    frame(2)
    for tick = 9, 24 do frame(tick / 4) end
    local line = probe.read("sailing:0.5:1.5,volley:1.5:2.5,autoAim:5.25:6")
    assert.matches("sailing_count=4 ", line, 1, true)
    assert.matches("sailing_status=ok", line, 1, true)
    assert.matches("volley_count=4 ", line, 1, true)
    assert.matches("volley_status=ok", line, 1, true)
    assert.matches("autoAim_count=3 ", line, 1, true)
    assert.matches("autoAim_seconds=0.750000", line, 1, true)
    assert.matches("autoAim_fps=4.000000", line, 1, true)
    assert.matches("autoAim_status=ok", line, 1, true)
    local combined = probe.read("autoAim:0.5:1.5,autoAim:5.25:6")
    assert.matches("autoAim_count=7 ", combined, 1, true)
    assert.matches("autoAim_seconds=1.750000", combined, 1, true)
    assert.matches("autoAim_fps=4.000000", combined, 1, true)
    assert.matches("autoAim_status=ok", combined, 1, true)
  end)

  it("数值区间回绕重叠时优先最近区段，跨回退窗标 clock_reversed", function()
    local probe, frame = client()
    for tick = 1, 24 do frame(tick / 4) end
    for tick = 6, 14 do frame(tick / 2) end
    local completed = probe.read("sailing:0.5:1.5")
    assert.matches("sailing_count=4 ", completed, 1, true)
    assert.matches("sailing_fps=4.000000", completed, 1, true)
    assert.matches("sailing_status=ok", completed, 1, true)
    local overlapping = probe.read("autoAim:3.5:5.5")
    assert.matches("autoAim_count=4 ", overlapping, 1, true)
    assert.matches("autoAim_fps=2.000000", overlapping, 1, true)
    assert.matches("autoAim_status=ok", overlapping, 1, true)
    local crossing = probe.read("volley:1:6.5")
    assert.matches("volley_seconds=5.500000", crossing, 1, true)
    assert.matches("volley_status=clock_reversed", crossing, 1, true)
    assert.is_nil(crossing:find("volley_fps=", 1, true))
    local after = probe.read("volley:6:7")
    assert.matches("volley_count=2 ", after, 1, true)
    assert.matches("volley_fps=2.000000", after, 1, true)
    assert.matches("volley_status=ok", after, 1, true)
  end)

  it("反转落在窗内或边界标 clock_reversed，窗外缺证仍按原语义判定", function()
    local probe, frame = client()
    for tick = 1, 12 do frame(tick / 4) end
    frame(2)
    frame(2.25)
    frame(2.5)
    local inside = probe.read("autoAim:1.5:3.25")
    assert.matches("autoAim_count=6 ", inside, 1, true)
    assert.matches("autoAim_status=clock_reversed", inside, 1, true)
    assert.is_nil(inside:find("autoAim_fps=", 1, true))
    local boundary = probe.read("volley:3:3.25")
    assert.matches("volley_status=clock_reversed", boundary, 1, true)
    assert.is_nil(boundary:find("volley_fps=", 1, true))
    frame(3.25)
    frame(3.5)
    local uncovered = probe.read("sailing:3.3:4.5")
    assert.matches("sailing_status=uncovered", uncovered, 1, true)
    assert.is_nil(uncovered:find("sailing_fps=", 1, true))
  end)

  it("多次回退后按最近区段归属重叠窗，跨多段窗不发布 FPS", function()
    local probe, frame = client()
    for tick = 1, 20 do frame(tick / 4) end
    for tick = 4, 8 do frame(tick / 2) end
    for tick = 1, 6 do frame(tick) end
    local completed = probe.read("sailing:0.5:1.5")
    assert.matches("sailing_count=4 ", completed, 1, true)
    assert.matches("sailing_fps=4.000000", completed, 1, true)
    assert.matches("sailing_status=ok", completed, 1, true)
    local overlap = probe.read("autoAim:2:4")
    assert.matches("autoAim_count=2 ", overlap, 1, true)
    assert.matches("autoAim_fps=1.000000", overlap, 1, true)
    assert.matches("autoAim_status=ok", overlap, 1, true)
    local after = probe.read("volley:4:6")
    assert.matches("volley_count=2 ", after, 1, true)
    assert.matches("volley_fps=1.000000", after, 1, true)
    assert.matches("volley_status=ok", after, 1, true)
    local crossing = probe.read("volley:0.5:5.5")
    assert.matches("volley_seconds=5.000000", crossing, 1, true)
    assert.matches("volley_status=clock_reversed", crossing, 1, true)
    assert.is_nil(crossing:find("volley_fps=", 1, true))
  end)

  it("分段后保持半开计数与缺证优先级，混合汇总保留计数和时长", function()
    local probe, frame = client()
    for tick = 1, 12 do frame(tick / 4) end
    frame(2)
    frame(2.25)
    frame(2.5)
    frame(3.5)
    frame(4)
    local halfOpen = probe.read("sailing:2:2.5")
    assert.matches("sailing_count=2 ", halfOpen, 1, true)
    assert.matches("sailing_seconds=0.500000", halfOpen, 1, true)
    assert.matches("sailing_fps=4.000000", halfOpen, 1, true)
    assert.matches("sailing_status=ok", halfOpen, 1, true)
    local noFrames = probe.read("volley:2.5:2.75")
    assert.matches("volley_status=no_frames", noFrames, 1, true)
    assert.is_nil(noFrames:find("volley_fps=", 1, true))
    local stall = probe.read("autoAim:2.4:3")
    assert.matches("autoAim_count=1 ", stall, 1, true)
    assert.matches("autoAim_status=boundary_stall", stall, 1, true)
    assert.is_nil(stall:find("autoAim_fps=", 1, true))
    local uncovered = probe.read("autoAim:3.6:4.5")
    assert.matches("autoAim_count=1 ", uncovered, 1, true)
    assert.matches("autoAim_status=uncovered", uncovered, 1, true)
    assert.is_nil(uncovered:find("autoAim_fps=", 1, true))
    local mixed = probe.read("autoAim:2:2.5,autoAim:3.6:4.5")
    assert.matches("autoAim_count=3 ", mixed, 1, true)
    assert.matches("autoAim_seconds=1.400000", mixed, 1, true)
    assert.matches("autoAim_status=uncovered", mixed, 1, true)
    assert.is_nil(mixed:find("autoAim_fps=", 1, true))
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

  it("持久负载门禁允许冷启动超额，拒绝稳态超额或缺少稳态回执", function()
    local script = [[
      $ErrorActionPreference = 'Stop';
      . ./tools/e2e/m2_load.ps1;
      $Persistent = $true;
      function Save-Report { $report.saved = $true }
      $report = @{c3 = @{passed = $true}; readStats = @{
        budget = @{limit = 100; windowSeconds = 60; withinLimit = $false};
        periods = @{coldStart = @{rolling60sPeakReads = 160; withinLimit = $false};
          steady = @{rolling60sPeakReads = 100; withinLimit = $true}}
      }};
      Assert-M2SteadyReadBudget;
      if (!$report.c3.passed) { throw 'cold start blocked' }
      $report.readStats.periods.steady = @{rolling60sPeakReads = 101; withinLimit = $false};
      try { Assert-M2SteadyReadBudget; throw 'missing steady gate' } catch {
        if ($_.Exception.Message -notmatch '101.*100') { throw }
      }
      if ($report.c3.passed -or !$report.saved) { throw 'gate result missing' }
      $report.readStats.periods.steady = $null;
      try { Assert-M2SteadyReadBudget; throw 'missing receipt gate' } catch {
        if ($_.Exception.Message -notmatch '缺少稳态读预算回执') { throw }
      };
      exit 0
    ]]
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
      function Wait-Duel($predicate, $message) { throw $message }
      function Read-M2LoadStats {
        $report.collects++;
        if ($rejectStats) { throw 'stats-failure' }
        $report.readStats = @{totalReads = 137};
      }
      foreach ($rejectStats in $false, $true) {
        $report = @{phase = 'load'; collects = 0};
        try { Invoke-M2Load; throw 'expected failure' } catch {
          if ($_.Exception.Message -ne '分泊出港未完成') { throw }
        }
        if (!$report.saved -or $report.collects -ne 1 -or !$report.loadCleanupFailure -or !$report.loadViewStopFailure) {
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
