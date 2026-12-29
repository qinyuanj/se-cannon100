# 由 m0_smoke.ps1 -Scenario Load8/Load32/Load64/Load100 调用。
function Invoke-M2Query([string]$Platform, [string]$Command) {
  $deadline = [DateTime]::UtcNow.AddSeconds(105)
  do {
    try {
      return Invoke-DuelCode $Platform $Command
    } catch {
      if ("$_" -notmatch "EDITOR_MAIN_THREAD_BUSY|RPC_TIMEOUT|CONNECTION_ERROR" -or
          [DateTime]::UtcNow -ge $deadline) { throw }
      $report.loadReadTimeouts++
      Write-Host "[M2] $Platform 读取超时 $($report.phase) $([DateTime]::UtcNow.ToString('o'))"
      Start-Sleep -Seconds 2
    }
  } while ($true)
}

function Read-M2Load([string]$Command = "read()") {
  $code = "return require('server.main').loadProbe.$Command"
  $line = if ($Command -match '^(read|firing)\(') { Invoke-M2Query server $code } else { Invoke-DuelCode server $code }
  $sample = Read-ProbeFields $line M2_LOAD
  if ($sample.run -cne $report.runtime.server.run -or $sample.clients -ne "1") {
    throw "运行号或实连人数不匹配 $line"
  }
  $report.load = $sample
  if ([bool]::Parse($sample.persistent) -ne [bool]$Persistent) { throw "负载存储模式与请求不符 $line" }
  if ($sample.error -ne "none" -and $sample.phase -ne "stopped") { throw "负载调度失败 $line" }
  return $sample
}

function Read-M2LoadStats {
  $json = Invoke-M2Query server "return require('server.main').loadProbe.readStats()"
  $readStats = $json | ConvertFrom-Json -AsHashtable
  if ($readStats.budget.clients -ne 1 -or $readStats.budget.limit -le 0 -or
      $readStats.budget.windowSeconds -le 0 -or !$readStats.byStage -or !$readStats.periods.steady -or
      !$readStats.dispatches -or !$readStats.admission -or !$readStats.unknown -or
      $null -eq $readStats.dispatches.actual -or $null -eq $readStats.dispatches.failed -or
      $null -eq $readStats.admission.notDispatched -or $null -eq $readStats.admission.queued) {
    throw "读预算回执缺少单实连预算、派发准入分类或阶段统计"
  }
  $report.readStats = $readStats
}

function Assert-M2SteadyReadBudget {
  if (!$Persistent) { return }
  $steady = $report.readStats.periods.steady
  if ($steady.withinLimit -eq $true) { return }
  $report.c3.passed = $false
  if (!$steady) {
    $report.readBudgetFailureCode = "missing_steady_receipt"
  } else {
    $report.readBudgetFailureCode = "steady_read_limit_exceeded"
  }
  Save-Report
  if (!$steady) { throw "缺少稳态读预算回执 $($report.readStatsError)" }
  throw "单实连稳态读峰值（固定窗 $($steady.fixed60sPeakReads)，滚动窗 $($steady.rolling60sPeakReads)）超过每 $($report.readStats.budget.windowSeconds) 秒 $($report.readStats.budget.limit) 次预算"
}

function Get-M2FrameWindows($Sample, $View) {
  $windows = [ordered]@{ clock = "Heartbeat"; duration_clock = "World.GetServerTime" }
  foreach ($phase in "sailing", "volley", "autoAim") {
    $window = [ordered]@{ status = "missing_bounds"; sample_count = $null; duration_s = $null; real_fps = $null }
    $windows[$phase] = $window
    if ($Sample.frameBounds -cnotmatch "(^|,)${phase}:") { continue }
    $window.status = "missing_receipt"
    if (!$View -or !$View["${phase}_status"] -or $null -eq $View["${phase}_count"] -or
        $null -eq $View["${phase}_seconds"]) { continue }
    $window.sample_count = [int]$View["${phase}_count"]
    $window.duration_s = [double]$View["${phase}_seconds"]
    if ($View["${phase}_status"] -eq "ok") {
      if ($window.sample_count -le 0 -or $window.duration_s -le 0 -or !$View["${phase}_fps"]) { continue }
      $window.real_fps = [double]$View["${phase}_fps"]
    }
    $window.status = $View["${phase}_status"]
  }
  return $windows
}

function Read-M2View([string]$Method = "read", $Sample) {
  $argument = ""
  if ($Sample.frameBounds -and $Sample.frameBounds -ne "none") {
    if ($Sample.frameBounds -cnotmatch '\A(?:[a-zA-Z]+:[0-9.eE+-]+:[0-9.eE+-]+,?)+\z') {
      throw "负载采样边界格式异常"
    }
    $argument = "'$($Sample.frameBounds)'"
  }
  $code = "return require('client.main').loadView.$Method($argument)"
  $line = if ($Method -eq "read") { Invoke-M2Query client $code } else { Invoke-DuelCode client $code }
  $view = Read-ProbeFields $line M2_VIEW
  if ($view.run -cne $report.runtime.client.run) { throw "客户端运行号不匹配 $line" }
  if ($Sample) { $report.loadFrameWindows = Get-M2FrameWindows $Sample $view }
  $report.loadView = $view
  return $view
}

function Save-M2Checkpoint([string]$Stage) {
  $report.phase = "load_$Stage"
  $report.loadStages[$Stage] = [DateTime]::UtcNow.ToString("o")
  Save-Report
  Write-Host "[M2] $Stage $($report.loadStages[$Stage])"
}

function Invoke-M2Load {
  $size = [int]$Scenario.Substring(4)
  $stableSeconds = if ($FullTier) { 60 } else { 12 }
  $cannon, $torpedo = if ($FullTier) { 18, 2 } else { 3, 1 }
  $report.loadWindows = [ordered]@{}
  $report.loadFrameWindows = Get-M2FrameWindows
  $firing = $null
  $report.loadStages = [ordered]@{}
  $report.loadReadTimeouts = 0
  $report.manualReview = @{ steering = "pending"; impact = "pending" }
  $serverProbeLoaded = $false
  $clientProbeLoaded = $false
  try {
    Start-C3Helm
    Move-C3Ship A 123.5 64
    Read-DuelProbe server m2_load_probe | Out-Null
    $serverProbeLoaded = $true
    Read-M2Load | Out-Null
    Read-DuelProbe client m2_load_client | Out-Null
    $clientProbeLoaded = $true
    $report.loadWindows.departure = Read-M1Metrics $metricsHandle -Split
    $started = Read-M2Load "start($size)"
    $formed = Wait-Duel {
      $sample = Read-M2Load
      if ($sample.phase -eq "formed") { return $sample }
      Save-Report
      Start-Sleep -Seconds 1
    } "分泊出港未完成" 420
    Save-C3Step formed $formed
    foreach ($key in "outside","ships","units","capacity","occupied","created") {
      if ([int]$formed[$key] -ne $size) { throw "集结时 $key 异常 $($formed[$key])" }
    }
    if ($FullTier -and [int]$formed.fullShips -ne $size) { throw "满阶舰数量异常" }
    $report.loadWindows.sailing = Read-M1Metrics $metricsHandle -Split
    $volley = Read-M2Load "fire(true)"
    if ($FullTier) {
      Send-ShipInput W 350
      $moved = Read-M2Load
      $report.c3.keyboard = [ordered]@{
        key = "W"; milliseconds = 350
        beforeX = $volley.playerX; beforeZ = $volley.playerZ
        afterX = $moved.playerX; afterZ = $moved.playerZ
      }
      if ($moved.playerX -eq "none" -or [double]$moved.playerX -ge [double]$volley.playerX) {
        throw "齐射后 W 键未推动实连船前进"
      }
    }
    Save-C3Step volley $volley
    if ([int]$volley.volleyShips -ne $size -or [int]$volley.volleyPlayers -ne 1 -or
        [int]$volley.cannon -ne $cannon * $size -or [int]$volley.torpedo -ne $torpedo * $size -or
        [int]$volley.peakInFlight -ne ($cannon + $torpedo) * $size) {
      throw "同刻齐射或在途登记数不符"
    }
    Wait-Duel {
      $sample = Read-M2Load
      if ($sample.inFlight -eq "0" -and [int]$sample.battleSteps -gt 0) { return $sample }
    } "首轮弹道未结算" 60 | Out-Null
    $report.loadWindows.volley = Read-M1Metrics $metricsHandle -Split
    Save-M2Checkpoint volleyResolved
    $aim = Read-M2Load "aim($($FullTier.ToString().ToLowerInvariant()))"
    Save-M2Checkpoint aimRequested
    if ($FullTier) {
      Move-C3Ship A 120 67
      Save-M2Checkpoint steeringComplete
    }
    $impact = Wait-Duel {
      $view = Read-M2View -Sample $aim
      if ([int]$view.damageTexts -gt 0 -and $view.sample -ne "none") { return $view }
    } "客户端缺少有效受击与飘字" 60
    Save-M2Checkpoint impactReceived
    if ($impact.sample -cnotmatch '^[a-zA-Z0-9_:{}.-]+$') { throw "受击标识异常" }
    $matchHit = Read-M2Load "read('$($impact.sample)')"
    if ($matchHit.matched -ne "true") { throw "双端命中不符 $($impact.sample)" }
    Save-M2Checkpoint impactMatched
    Save-C3Step impact $impact
    $impactTimeout = 60 + [Math]::Ceiling([double]$aim.aimWaitSeconds)
    $autoImpact = Wait-Duel {
      $view = Read-M2View
      if ($view.latest -cnotmatch '^[a-zA-Z0-9_:{}.-]+$') { throw "自瞄受击标识异常" }
      $matchHit = Read-M2Load "read('$($view.latest)')"
      if ($matchHit.autoMatched -eq "true") { return $view }
    } "缺少双端一致的自瞄命中" $impactTimeout
    Save-M2Checkpoint autoMatched
    Save-C3Step autoImpact $autoImpact
    $firing = Wait-Duel {
      $sample = Read-M2Load "firing()"
      if ([int]$sample.enabled -eq $size -and [double]$sample.steadySeconds -ge $stableSeconds) { return $sample }
      if ($sample.stopReason) { throw "服务端提前停火 $($sample.stopReason)" }
      if (-not $FullTier -and [int]$sample.alive -lt 2 -and [double]$sample.idleSeconds -gt 0) { return $sample }
      Save-Report
      Start-Sleep -Seconds 1
    } "自瞄交火未完成" 180
    $aimMetrics = Read-M1Metrics $metricsHandle -Split
    $boundary = Read-M2Load
    if ($report.loadReadTimeouts -or $firing.stopReason -or $boundary.phase -eq "stopped") {
      $report.loadWindows.autoAimMixed = $aimMetrics
    } else {
      $report.loadWindows.autoAim = $aimMetrics
    }
    $firing.view = Read-M2View -Sample $firing
    Save-C3Step firing $firing
    if ([double]$firing.steadySeconds -le 0) { throw "没有有效自瞄交火窗口" }
    $rate = [double]$firing.steadyWrites * 60 / [double]$firing.steadySeconds
    $report.writeRate = [ordered]@{
      persistent = [bool]$Persistent; attemptsPerMinute = $rate
      returnedPerMinute = [double]$firing.steadyReturned * 60 / [double]$firing.steadySeconds
      estimate100 = 1100; budget100 = 2250
    }
    if ($size -eq 100) {
      $report.writeRate.deltaEstimate = $rate - $report.writeRate.estimate100
      $report.writeRate.deltaBudget = $rate - $report.writeRate.budget100
    }
    if ([double]$firing.steadySeconds -lt $stableSeconds) {
      throw "有效自瞄交火仅 $($firing.steadySeconds) 秒，未达到 $stableSeconds 秒"
    }
    foreach ($key in "autoCannon","autoTorpedo","volleyHits","autoHits","hits","battleSteps","steadySteps") {
      if ([int]$firing[$key] -le 0) { throw "自瞄交火缺少 $key" }
    }
  } catch {
    $report.loadFailure = @{ phase = $report.phase; error = [string]$_ }
    throw
  } finally {
    try {
      if ($serverProbeLoaded) {
        if ($FullTier -and $report.loadFailure -and $report.loadStages.aimRequested) {
          $report.interruptedFiring = Wait-Duel {
            $sample = Read-M2Load "firing()"
            if ($sample.stopReason -or [double]$sample.steadySeconds -ge $stableSeconds) { return $sample }
            Start-Sleep -Seconds 1
          } "等待服务端自主停火超时" 120
          Save-Report
        }
        $report.stopRequested = Read-M2Load "stop()"
        $frameSample = $firing ?? $report.interruptedFiring ?? $report.stopRequested
        if (-not $started -and $report.stopRequested.phase -eq "idle") { throw "船队启动失败，无需等待清场" }
        $closed = Wait-Duel {
          $sample = Read-M2Load
          $view = Read-M2View -Sample $frameSample
          if ($view.idleCannon -ne "0" -or $view.idleTorpedo -ne "0") { $report.waitingPool = $view }
          if ($sample.cleaned -eq "true" -and $view.cleaned -eq "true") { return $sample }
          Save-Report
          Start-Sleep -Milliseconds 500
        } "双端清场未完成" 90
        $endMetrics = Read-M1Metrics $metricsHandle -Split
        if ($report.loadWindows.autoAim -or $report.loadWindows.autoAimMixed) {
          $report.loadWindows.cleanup = $endMetrics
        } else {
          $report.loadWindows.aimThroughCleanup = $endMetrics
        }
        $closed.view = $report.loadView
        Save-C3Step cleared $closed
        if ($report.loadFailure) {
          $report.lateHits = [ordered]@{}
          foreach ($field in "sample", "latest") {
            $hit = $closed.view[$field]
            if ($hit -and $hit -ne "none" -and $hit -cmatch '^[a-zA-Z0-9_:{}.-]+$') {
              $checked = Read-M2Load "read('$hit')"
              $report.lateHits[$field] = @{ matched = $checked.matched; autoMatched = $checked.autoMatched }
            }
          }
          $report.load = $closed
          Save-Report
        }
      }
    } catch {
      $report.loadCleanupFailure = [string]$_
      if (!$report.loadFailure) { throw }
    } finally {
      if ($serverProbeLoaded) {
        try { Read-M2LoadStats } catch { $report.readStatsError = [string]$_ }
      }
      try {
        if ($clientProbeLoaded) { Read-M2View stop | Out-Null }
      } catch {
        $report.loadViewStopFailure = [string]$_
        if (!$report.loadFailure -and !$report.loadCleanupFailure) { throw }
      } finally {
        try { Save-Report } catch { Write-Warning "[M2] 保存读预算和清场回执失败 $_" }
      }
    }
  }
  $report.load = $closed
  $report.c3.passed = $closed.capacity -eq "2" -and $closed.occupied -eq "1" -and $closed.error -eq "none"
  Assert-M2SteadyReadBudget
}
