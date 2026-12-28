# m0_smoke.ps1 指标采集封装。调用前先 dot-source 本文件（其内部复用 Invoke-DuelCode / Read-DuelProbe）。
# 25 局接入（m0_smoke.ps1 已 dot-source m1_duel.ps1 后加载本文件）：
# 1) 首轮 M0 截图之后、$Assets/$Voyage/$Duel/$Contest 与 $case.invoke 各分支之前：
#    $metricsHandle = Start-M1Metrics -Platform client -ExpectedRun $report.runtime.client.run -PlaySession $report.play_session -CliPath $CliPath
# 2) 上述场景分支全部完成后、`$session = $report.play_session` 会话核对之前：
#    $report.metrics = Stop-M1Metrics -Handle $metricsHandle
# 3) 外层 finally 的 play stop 之前兜底（不新增性能硬门槛）：
#    if ($metricsHandle -and -not $metricsHandle.Stopped) { try { $report.metrics = Stop-M1Metrics -Handle $metricsHandle } catch { $report.metrics_error = [string]$_ } }
# 长稳：同一 handle 可任意次调用 Read-M1Metrics -Handle $h，只读取累计值，不重置窗口，不重启监听。
# 阈值仅作观察建议（enforced=false）：逻辑帧按仓库 30Hz 预算参考 avg_fps、low1_fps 与 over33_pct，
# 并优先与同类场景多局中位数比较；Lua/进程内存看相同长稳时长下的增量趋势，不设硬门槛。

function Invoke-M1MetricsCli([string]$CliPath, [string[]]$CliArgs) {
  $raw = & $CliPath --json --timeout 60 @CliArgs 2>&1 | Out-String
  $code = $LASTEXITCODE
  $data = $null
  $objStart = $raw.IndexOf("{")
  $arrStart = $raw.IndexOf("[")
  $start = if ($objStart -lt 0) { $arrStart } elseif ($arrStart -lt 0) { $objStart } else { [Math]::Min($objStart, $arrStart) }
  if ($start -ge 0) {
    try { $data = $raw.Substring($start) | ConvertFrom-Json } catch { $data = $null }
  }
  return [pscustomobject]@{ ExitCode = $code; Data = $data }
}

function Get-M1MetricsProcessSample([int]$ProcessId, [int64]$StartTicks) {
  if ($ProcessId -le 0) { return [pscustomobject]@{ ok = $false; ws = $null; private = $null; reason = "pid_unresolved" } }
  try {
    $p = Get-Process -Id $ProcessId -ErrorAction Stop
    if ($StartTicks -gt 0 -and $p.StartTime.ToUniversalTime().Ticks -ne $StartTicks) {
      return [pscustomobject]@{ ok = $false; ws = $null; private = $null; reason = "pid_reused" }
    }
    return [pscustomobject]@{ ok = $true; ws = [int64]$p.WorkingSet64; private = [int64]$p.PrivateMemorySize64; reason = "ok" }
  } catch {
    return [pscustomobject]@{ ok = $false; ws = $null; private = $null; reason = "process_exited_or_unreadable" }
  }
}

function Resolve-M1MetricsEditorPid([string]$CliPath, $Status, [string]$PlaySession) {
  $list = Invoke-M1MetricsCli $CliPath @("editor-instances", "list")
  if ($list.ExitCode -ne 0 -or -not $list.Data) {
    return [pscustomobject]@{ ok = $false; pid = 0; reason = "instance_list_unavailable" }
  }
  $rows = @()
  foreach ($name in "instances", "items", "data") {
    $prop = $list.Data.PSObject.Properties[$name]
    if ($prop) { $rows += @($prop.Value) }
  }
  $expanded = @()
  foreach ($row in $rows) {
    if ($row -and $row.PSObject.Properties["pid"]) { $expanded += $row }
    elseif ($row) {
      foreach ($child in $row.PSObject.Properties.Value) {
        if ($child -and $child.PSObject.Properties["pid"]) { $expanded += $child }
      }
    }
  }
  if ($list.Data -is [System.Collections.IEnumerable] -and $list.Data -isnot [string]) {
    foreach ($row in $list.Data) { if ($row -and $row.PSObject.Properties["pid"]) { $expanded += $row } }
  }
  $ports = @{}
  foreach ($row in $expanded) {
    $port = if ($row.PSObject.Properties["http_port"]) { [int]$row.http_port } elseif ($row.PSObject.Properties["port"]) { [int]$row.port } else { 0 }
    if ($port -gt 0 -and $port -le 65535) { $ports[$port] = [int]$row.pid }
  }
  foreach ($name in "http_port", "port") {
    $prop = $Status.PSObject.Properties[$name]
    if ($prop -and [int]$prop.Value -gt 0 -and -not $ports.ContainsKey([int]$prop.Value)) {
      $ports[[int]$prop.Value] = 0
    }
  }

  $pids = [System.Collections.Generic.HashSet[int]]::new()
  foreach ($port in $ports.Keys) {
    $probe = Invoke-M1MetricsCli $CliPath @("--editor-instance", [string]$port, "status")
    $s = $probe.Data
    if ($probe.ExitCode -ne 0 -or -not $s -or $s.in_game_runtime -ne $true) { continue }
    if ($PlaySession -and [string]$s.play_session -cne $PlaySession) { continue }
    if ($Status.map_id -and $s.map_id -and [string]$s.map_id -cne [string]$Status.map_id) { continue }
    $candidate = 0
    if ($s.PSObject.Properties["pid"] -and [int]$s.pid -gt 0) { $candidate = [int]$s.pid }
    elseif ($ports[$port] -gt 0) { $candidate = [int]$ports[$port] }
    if ($candidate -gt 0) {
      try { $null = Get-Process -Id $candidate -ErrorAction Stop; $null = $pids.Add($candidate) } catch {}
    }
  }
  if ($pids.Count -eq 1) {
    $only = @($pids)[0]
    return [pscustomobject]@{ ok = $true; pid = [int]$only; reason = "verified_play_session_port" }
  }
  $reason = if ($pids.Count -eq 0) { "no_port_status_session_match" } else { "ambiguous_matching_pid_count_$($pids.Count)" }
  return [pscustomobject]@{ ok = $false; pid = 0; reason = $reason }
}

function Read-M1MetricNumber($Fields, [string]$Key) {
  $value = $Fields[$Key]
  if ($null -eq $value -or $value -eq "none") { return $null }
  $number = 0.0
  if (-not [double]::TryParse([string]$value, [Globalization.NumberStyles]::Float,
      [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -or
      [double]::IsNaN($number) -or [double]::IsInfinity($number)) {
    throw "指标字段 $Key 数值无效: $value"
  }
  return $number
}

function Read-M1MetricInteger($Fields, [string]$Key) {
  $value = Read-M1MetricNumber $Fields $Key
  if ($null -eq $value) { return $null }
  return [int64]$value
}

function Read-M1Metrics([Parameter(Mandatory = $true)]$Handle, [switch]$Stop) {
  if (-not $Handle.Stopped) {
    if (Get-Command Get-EditorStatus -ErrorAction SilentlyContinue) {
      $current = Get-EditorStatus
      if ($current.in_game_runtime -ne $true -or
          ($Handle.PlaySession -and [string]$current.play_session -cne [string]$Handle.PlaySession)) {
        throw "指标读取时试玩会话已结束或切换"
      }
    }
  }
  $method = if ($Stop) { "stop" } else { "read" }
  $source = "local m=require('$($Handle.Platform).main'); local p=m.metricsProbe; " +
    "if not p then return 'M1_METRICS ok=false error=probe_missing' end; return p.$method()"
  $line = Invoke-DuelCode $Handle.Platform $source
  $f = Read-ProbeFields $line "M1_METRICS"
  if ($f.ok -ne "true" -or $f.side -cne $Handle.Platform -or $f.run -cne $Handle.ExpectedRun -or
      $f.start_run -cne $Handle.ExpectedRun -or $f.run_changed -eq "true") {
    throw "指标探针运行号或端不符: $line"
  }
  $mem = if ($Handle.ProcessId -gt 0) {
    Get-M1MetricsProcessSample $Handle.ProcessId $Handle.ProcessStartTicks
  } else {
    [pscustomobject]@{ ok = $false; ws = $null; private = $null; reason = $Handle.ProcessReason }
  }
  if ($mem.ok) {
    $Handle.OsSamples = [int64]$Handle.OsSamples + 1
    $Handle.OsMinWs = if ($null -ne $Handle.OsMinWs) { [Math]::Min([int64]$Handle.OsMinWs, [int64]$mem.ws) } else { [int64]$mem.ws }
    $Handle.OsMaxWs = if ($null -ne $Handle.OsMaxWs) { [Math]::Max([int64]$Handle.OsMaxWs, [int64]$mem.ws) } else { [int64]$mem.ws }
  }
  $startMem = $Handle.OsStart
  $deltaWs = if ($mem.ok -and $startMem.ok) { [int64]$mem.ws - [int64]$startMem.ws } else { $null }
  $deltaPrivate = if ($mem.ok -and $startMem.ok) { [int64]$mem.private - [int64]$startMem.private } else { $null }

  $record = [ordered]@{
    platform = $Handle.Platform; state = $f.state; mode = $f.mode
    run = $f.run; start_run = $f.start_run; expected_run = $Handle.ExpectedRun
    play_session = $Handle.PlaySession; lua_session = $f.banner_session
    clock = $f.clock; fps_scope = $f.fps_scope; clock_fallback = ($f.clock_fallback -eq "true")
    sample_unit = $f.sample_unit; sample_status = $f.sample_status
    callbacks = Read-M1MetricInteger $f callbacks; sample_count = Read-M1MetricInteger $f samples
    invalid_dt_count = Read-M1MetricInteger $f invalid_dt
    duration_s = Read-M1MetricNumber $f duration_s; duration_status = $f.duration_status
    duration_clock = $f.clock_source; frame_time_s = Read-M1MetricNumber $f frame_time_s
    avg_fps = Read-M1MetricNumber $f avg_fps; avg_frame_ms = Read-M1MetricNumber $f avg_frame_ms
    avg_fps_method = $f.avg_fps_method
    low1_fps = Read-M1MetricNumber $f low1_fps; low1_frame_ms = Read-M1MetricNumber $f low1_frame_ms
    low1_frame_count = Read-M1MetricInteger $f low1_frame_count; low1_method = $f.low1_method
    max_frame_ms = Read-M1MetricNumber $f max_frame_ms
    over_33_34ms_count = Read-M1MetricInteger $f over33_count
    over_50ms_count = Read-M1MetricInteger $f over50_count
    over_33_34ms_pct = Read-M1MetricNumber $f over33_pct
    over_50ms_pct = Read-M1MetricNumber $f over50_pct
    render_status = $f.render_status; render_samples = Read-M1MetricInteger $f render_samples
    render_fps_avg = Read-M1MetricNumber $f render_fps_avg
    render_fps_last = Read-M1MetricNumber $f render_fps_last
    render_fps_min = Read-M1MetricNumber $f render_fps_min; render_scope = $f.render_scope
    lua_mem_status = $f.lua_mem_status; lua_mem_samples = Read-M1MetricInteger $f lua_mem_samples
    lua_mem_start_kb = Read-M1MetricNumber $f lua_mem_start_kb
    lua_mem_current_kb = Read-M1MetricNumber $f lua_mem_current_kb
    lua_mem_min_kb = Read-M1MetricNumber $f lua_mem_min_kb
    lua_mem_max_kb = Read-M1MetricNumber $f lua_mem_max_kb
    lua_mem_delta_kb = Read-M1MetricNumber $f lua_mem_delta_kb; lua_mem_scope = $f.lua_mem_scope
    os_mem_status = $(if ($mem.ok) { "ok" } else { "missing" })
    os_mem_reason = $(if ($mem.ok) { $Handle.ProcessReason } else { $mem.reason })
    os_mem_scope = "verified_editor_process_WorkingSet64_and_PrivateMemorySize64_bytes_includes_editor_not_isolated_VM"
    os_mem_pid = $(if ($Handle.ProcessId -gt 0) { $Handle.ProcessId } else { $null })
    os_mem_samples = [int64]$Handle.OsSamples
    os_mem_ws_bytes = $(if ($mem.ok) { [int64]$mem.ws } else { $null })
    os_mem_private_bytes = $(if ($mem.ok) { [int64]$mem.private } else { $null })
    os_mem_start_ws_bytes = $(if ($startMem.ok) { [int64]$startMem.ws } else { $null })
    os_mem_start_private_bytes = $(if ($startMem.ok) { [int64]$startMem.private } else { $null })
    os_mem_delta_ws_bytes = $deltaWs; os_mem_delta_private_bytes = $deltaPrivate
    os_mem_observed_min_ws_bytes = $Handle.OsMinWs; os_mem_observed_max_ws_bytes = $Handle.OsMaxWs
    captured_at = [DateTimeOffset]::UtcNow.ToString("o"); raw = $line
  }
  $nullableKeys = @(
    "duration_s", "frame_time_s", "avg_fps", "avg_frame_ms", "low1_fps", "low1_frame_ms", "max_frame_ms",
    "over_33_34ms_pct", "over_50ms_pct", "render_fps_avg", "render_fps_last", "render_fps_min",
    "lua_mem_start_kb", "lua_mem_current_kb", "lua_mem_min_kb", "lua_mem_max_kb", "lua_mem_delta_kb",
    "os_mem_ws_bytes", "os_mem_private_bytes", "os_mem_start_ws_bytes", "os_mem_start_private_bytes",
    "os_mem_delta_ws_bytes", "os_mem_delta_private_bytes", "os_mem_observed_min_ws_bytes", "os_mem_observed_max_ws_bytes"
  )
  $missing = @($nullableKeys | Where-Object { $null -eq $record[$_] })
  $record.missing_fields = $missing
  $record.thresholds_enforced = $false
  if ($Stop) { $Handle.Stopped = $true }
  return [pscustomobject]$record
}

function Start-M1Metrics {
  param(
    [ValidateSet("client", "server")][string]$Platform = "client",
    [string]$ExpectedRun = "",
    [string]$PlaySession = "",
    [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe")
  )
  foreach ($name in "Invoke-DuelCode", "Read-DuelProbe", "Read-ProbeFields") {
    if (-not (Get-Command $name -ErrorAction SilentlyContinue)) { throw "缺少前置函数 $name（先加载 m0_smoke.ps1 与 m1_duel.ps1）" }
  }
  $status = $null
  if (Get-Command Get-EditorStatus -ErrorAction SilentlyContinue) {
    $status = Get-EditorStatus
    if ($status.in_game_runtime -ne $true) { throw "Start-M1Metrics 要求试玩处于 playing" }
    if (-not $PlaySession) { $PlaySession = [string]$status.play_session }
    if ($PlaySession -and [string]$status.play_session -cne $PlaySession) { throw "当前 play_session 与指定值不符" }
  }
  if (-not $ExpectedRun) {
    $bannerLine = Invoke-DuelCode $Platform "local b=require('$Platform.main').runtime.banner return 'M1_BANNER run=' .. b.runId"
    $ExpectedRun = (Read-ProbeFields $bannerLine "M1_BANNER").run
  }
  if (-not $ExpectedRun -or $ExpectedRun -eq "none") { throw "无法确定本局运行号" }

  $line = Read-DuelProbe $Platform m1_metrics_probe
  $f = Read-ProbeFields $line "M1_METRICS"
  if ($f.ok -ne "true" -or $f.state -cne "running" -or $f.run -cne $ExpectedRun -or $f.start_run -cne $ExpectedRun) {
    throw "指标探针启动失败或已被停止: $line"
  }
  $processId = 0
  $processReason = "status_unavailable"
  $startTicks = [int64]0
  if ($status) {
    $resolved = Resolve-M1MetricsEditorPid $CliPath $status $PlaySession
    $processId = [int]$resolved.pid
    $processReason = [string]$resolved.reason
  }
  if ($processId -gt 0) {
    try { $startTicks = (Get-Process -Id $processId -ErrorAction Stop).StartTime.ToUniversalTime().Ticks } catch { $startTicks = 0 }
  }
  $handle = [pscustomobject]@{
    Platform = $Platform; ExpectedRun = $ExpectedRun; PlaySession = $PlaySession
    StartedNew = ($f.mode -eq "start"); Stopped = $false
    ProcessId = $processId; ProcessStartTicks = $startTicks; ProcessReason = $processReason
    OsStart = $null; OsSamples = [int64]0; OsMinWs = $null; OsMaxWs = $null
  }
  $handle.OsStart = Get-M1MetricsProcessSample $processId $startTicks
  return $handle
}

function Stop-M1Metrics([Parameter(Mandatory = $true)]$Handle) {
  return Read-M1Metrics -Handle $Handle -Stop
}

function Get-M1MetricsThresholdAdvice {
  return [pscustomobject]@{
    enforced = $false
    logic_budget_fps = 30
    suggestions = @(
      "Heartbeat 口径的 avg_fps 是逻辑帧率，渲染帧率另看 render_fps_avg；不要混用两种口径。",
      "25 局汇总时按场景比较 avg_fps、low1_fps 与 over_33_34ms_pct 的中位数和离散度。",
      "长稳按固定时长窗口比较 lua_mem_delta_kb 与 os_mem_delta_ws_bytes 趋势，单次末值减初值含 GC 抖动。"
    )
  }
}
