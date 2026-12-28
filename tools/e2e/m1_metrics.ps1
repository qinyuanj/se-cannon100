# 复用 m0_smoke 的 CLI 和双端运行号。长稳期间重复 Read-M1Metrics，窗口从首次启动累计。
function Start-M1Metrics {
  $line = Read-DuelProbe client m1_metrics_probe
  $start = Read-ProbeFields $line M1_METRICS
  if ($start.run -cne $report.runtime.client.run) { throw "性能采样连接了其他客户端 $line" }
  $list = (Invoke-CliJson @("editor-instances","list")).Data
  $candidates = @($list.instances | Where-Object {
    $_.map_id -ceq $report.map_id -and $_.status -eq "alive" -and $_.pid -gt 0
  })
  if ($candidates.Count -gt 1) {
    $candidates = @($candidates | Where-Object { $EditorInstance -in [string]$_.pid, [string]$_.http_port })
  }
  if ($candidates.Count -ne 1) { throw "无法唯一定位本图的编辑器进程" }
  $proc = Get-Process -Id $candidates[0].pid -ErrorAction Stop
  return @{
    session = $report.play_session
    run = $start.run
    processId = $proc.Id
    created = $proc.StartTime
    initial = $proc.PrivateMemorySize64
  }
}

function Read-M1Metrics($Handle, [switch]$Stop, [switch]$Split) {
  $method = if ($Stop) { "stop" } elseif ($Split) { "split" } else { "read" }
  $line = Invoke-DuelCode client "return require('client.main').metricsProbe.$method()"
  $fields = Read-ProbeFields $line M1_METRICS
  $proc = Get-Process -Id $Handle.processId -ErrorAction Stop
  if ($Handle.run -cne $fields.run -or $Handle.session -cne $report.play_session -or
      $proc.StartTime -ne $Handle.created) { throw "采样期间会话、运行号或编辑器进程已切换" }
  $metrics = [ordered]@{
    play_session = $Handle.session
    run = $Handle.run
    scenario = $Scenario
    clock = "Heartbeat"
    duration_clock = "World.GetServerTime"
    render_source = "ProfileService.GetSceneProfileData.render_rate"
    memory_scope = "Studio editor process PrivateMemorySize64"
    editor_pid = $proc.Id
    private_start_bytes = $Handle.initial
    private_end_bytes = $proc.PrivateMemorySize64
    missing_fields = @()
  }
  if ($Split) {
    if ($Handle.windowStart) { $metrics.private_start_bytes = $Handle.windowStart }
    $Handle.windowStart = $metrics.private_end_bytes
  }
  foreach ($key in "duration_s","sample_count","frame_time_s","avg_fps","low1_fps","max_frame_ms",
      "over_50ms_count","render_samples","render_fps_avg","render_fps_min","lua_start_kib","lua_end_kib") {
    if ($fields[$key] -eq "none") {
      $metrics[$key] = $null
      $metrics.missing_fields += $key
    } else {
      $metrics[$key] = [double]::Parse($fields[$key], [Globalization.CultureInfo]::InvariantCulture)
    }
  }
  return $metrics
}
