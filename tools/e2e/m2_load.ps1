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

function Test-M2ReadCount($Value) {
  return ($Value -is [int] -or $Value -is [long] -or $Value -is [double]) -and
    [double]::IsFinite($Value) -and $Value -ge 0 -and $Value % 1 -eq 0
}

function Assert-M2SteadyReadBudget {
  if (!$Persistent) { return }
  $steady = $report.readStats.periods.steady
  $limit = $report.readStats.budget.limit
  $valid = (Test-M2ReadCount $limit) -and $limit -gt 0 -and
    (Test-M2ReadCount $steady.fixed60sPeakReads) -and (Test-M2ReadCount $steady.rolling60sPeakReads) -and
    $steady.withinLimit -is [bool]
  $withinLimit = $valid -and $steady.fixed60sPeakReads -le $limit -and $steady.rolling60sPeakReads -le $limit
  if ($withinLimit -and $steady.withinLimit) { return }
  $report.c3.passed = $false
  if (!$steady) {
    $report.readBudgetFailureCode = "missing_steady_receipt"
  } elseif (!$valid -or $withinLimit -ne $steady.withinLimit) {
    $report.readBudgetFailureCode = "invalid_steady_receipt"
  } else {
    $report.readBudgetFailureCode = "steady_read_limit_exceeded"
  }
  Save-Report
  if (!$steady) { throw "缺少稳态读预算回执 $($report.readStatsError)" }
  if ($report.readBudgetFailureCode -eq "invalid_steady_receipt") { throw "稳态读峰值缺失、数值非法或与预算判定不符" }
  throw "单实连稳态读峰值（固定窗 $($steady.fixed60sPeakReads)，滚动窗 $($steady.rolling60sPeakReads)）超过每 $($report.readStats.budget.windowSeconds) 秒 $($report.readStats.budget.limit) 次预算"
}

function Get-M2FrameWindows($Sample, $View, [string]$DurationClock = "World.GetServerTime") {
  $windows = [ordered]@{ clock = "Heartbeat"; duration_clock = $DurationClock }
  foreach ($phase in "sailing", "volley", "autoAim") {
    $window = [ordered]@{ status = "missing_bounds"; sample_count = $null; duration_s = $null; real_fps = $null }
    $windows[$phase] = $window
    if ($Sample.frameBounds -cnotmatch "(^|,)${phase}:") { continue }
    if ($View.error) {
      $window.status = $View.error
      continue
    }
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

function Assert-M2FrameWindows {
  if (!$FullTier) { return }
  foreach ($phase in "sailing", "volley", "autoAim") {
    $window = $report.loadFrameWindows[$phase]
    if ($window.status -ne "ok" -or !($window.real_fps -gt 0)) {
      $report.c3.passed = $false
      throw "满阶 $phase 帧率缺证，采样状态 $($window.status)"
    }
  }
}

# Studio 在约 10 MiB 时轮转。只拼接同局起点后的原文，仍需 CLI 验证运行号与完整性。
function Resolve-M2SessionLog([string]$LogPath, [string]$Session) {
  if (!(Test-Path -LiteralPath "$LogPath.old")) { return $LogPath }
  $stamp = '(?m)^\[\d\d:\d\d:\d\d\.\d{3}\] '
  $id = [regex]::Escape($Session) + '\r?$'
  $start = $stamp + '\[info/editor\] playtest start, id=' + $id
  $current = Get-Content -LiteralPath $LogPath -Raw -Encoding utf8
  if ($current -cmatch $start) { return $LogPath }
  $previous = Get-Content -LiteralPath "$LogPath.old" -Raw -Encoding utf8
  $match = [regex]::Match($previous, $start)
  if (!$match.Success) { return $LogPath }
  $text = $previous.Substring($match.Index) + $current
  $stop = [regex]::Match($text, $stamp + '\[info/client\] playtest stop, id=' + $id)
  if ($stop.Success) { $text = $text.Substring(0, $stop.Index + $stop.Length) }
  if ([regex]::Matches($text, $stamp + '\[info/editor\] playtest start, id=').Count -ne 1) {
    return $LogPath
  }
  $combined = Join-Path $OutDir "play-session-rotated.log"
  [IO.File]::WriteAllText($combined, $text)
  return $combined
}

# 满阶用 Studio 同一份双端日志复算，保留客户端世界时钟的独立结果供排查校时。
function Confirm-M2StudioFrames {
  $report.loadWorldFrameWindows = $report.loadFrameWindows
  $sample = ($report.c3.steps | Where-Object name -eq "firing").data
  $log = Join-Path $OutDir "play.log"
  $line = & lua "$PSScriptRoot/m2_studio_frames.lua" $log $sample.frameBounds $report.loadView.loggedFrames `
    $sample.windows $sample.steadySeconds
  if ($LASTEXITCODE -ne 0) { throw "无法复算 Studio 双端帧窗" }
  $view = Read-ProbeFields $line M2_LOG
  $report.loadFrameWindows = Get-M2FrameWindows $sample $view "Studio.log"
  Assert-M2FrameWindows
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

function Confirm-M2VolleyHit([string]$Hit) {
  if ($Hit -cnotmatch '^[a-zA-Z0-9_:{}.-]+$') { throw "受击标识异常" }
  $receipt = Read-M2Load "read('$Hit')"
  if ($receipt.volleyMatched -ne "true") { throw "首轮齐射双端命中不符 $Hit" }
  $report.c3.volleyHit = $Hit
}

function Read-M2Helm {
  $line = Invoke-DuelCode client "return require('client.main').m1Helm.read()"
  return Read-ProbeFields $line M1_HELM
}

function Invoke-M2Steering([ValidateSet("W", "S")][string]$Key, $Before) {
  $holdMs = 350
  $positionToleranceMeters = 0.1
  $direction = if ($Key -eq "W") { 1 } else { -1 }
  if (!$Before.playerX -or $Before.playerX -eq "none") { throw "操船前缺少实连船" }
  $previousSeq = [int](Read-M2Helm).inputSeq
  Send-ShipInput $Key $holdMs
  Wait-Duel {
    $helm = Read-M2Helm
    if ($helm.key -cne $Key -or [int]$helm.inputSeq -le $previousSeq) { return }
    $after = Read-M2Load
    if ($after.phase -ne "firing" -or $after.stopReason -or $after.playerX -eq "none") {
      throw "操船期间停火或实连船已离场"
    }
    $dx = [double]$after.playerX - [double]$Before.playerX
    $dz = [double]$after.playerZ - [double]$Before.playerZ
    $along = $direction * ($dx * [double]$helm.forwardX + $dz * [double]$helm.forwardZ)
    if ($along -le $positionToleranceMeters) { return }
    $client = Read-ShipPose client
    if ([Math]::Abs([double]$after.playerX - [double]$client.x) -gt $positionToleranceMeters -or
        [Math]::Abs([double]$after.playerZ - [double]$client.z) -gt $positionToleranceMeters) { return }
    return [ordered]@{
      key = $Key; milliseconds = $holdMs; steadySeconds = [double]$Before.steadySeconds
      inputSeq = [int]$helm.inputSeq; forwardX = $helm.forwardX; forwardZ = $helm.forwardZ; alongMeters = $along
      beforeX = $Before.playerX; beforeZ = $Before.playerZ; afterX = $after.playerX; afterZ = $after.playerZ
      clientX = $client.x; clientZ = $client.z; autoHits = [int]$after.autoHits
    }
  } "交火期间 $Key 操船未取得同向位移和双端一致的船位"
}

function Confirm-M2Steering([int]$ForwardSeconds, [int]$ReverseSeconds) {
  $report.c3.steering = @()
  foreach ($step in @{ seconds = $ForwardSeconds; key = "W" }, @{ seconds = $ReverseSeconds; key = "S" }) {
    $before = Wait-Duel {
      $sample = Read-M2Load "firing()"
      if ($sample.stopReason) { throw "操船前已停火 $($sample.stopReason)" }
      if ([double]$sample.steadySeconds -ge $step.seconds) { return $sample }
      Start-Sleep -Milliseconds 500
    } "交火未达到 $($step.seconds) 秒操船检查点" 90
    $report.c3.steering += Invoke-M2Steering $step.key $before
    Save-Report
  }
}

function Invoke-M2Load {
  $size = [int]$Scenario.Substring(4)
  $stableSeconds = if ($FullTier) { 60 } else { 12 }
  $smallFleetShips = 8
  $steering = if ($size -eq $smallFleetShips) {
    @{ ForwardSeconds = 3; ReverseSeconds = 6 }
  } else {
    @{ ForwardSeconds = 15; ReverseSeconds = 45 }
  }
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
    $baseline = Read-M2Load
    $baselineCapacity = [int]$baseline.capacity
    $expectedFormedCapacity = [Math]::Max($baselineCapacity, $size)
    Read-DuelProbe client m2_load_client | Out-Null
    $clientProbeLoaded = $true
    if ($FullTier) { Read-M2View startLog | Out-Null }
    $report.loadWindows.departure = Read-M1Metrics $metricsHandle -Split
    $started = Read-M2Load "start($size,$(([bool]$FullTier).ToString().ToLowerInvariant()))"
    $formed = Wait-Duel {
      $sample = Read-M2Load
      if ($sample.phase -eq "formed") { return $sample }
      Save-Report
      Start-Sleep -Seconds 1
    } "分泊出港未完成" 420
    Save-C3Step formed $formed
    foreach ($key in "outside","ships","units","occupied","created") {
      if ([int]$formed[$key] -ne $size) { throw "集结时 $key 异常 $($formed[$key])" }
    }
    if ([int]$formed.capacity -ne $expectedFormedCapacity) {
      throw "集结时 capacity 异常 $($formed.capacity)，预期 $expectedFormedCapacity"
    }
    if ($FullTier -and [int]$formed.fullShips -ne $size) { throw "满阶舰数量异常" }
    $report.loadWindows.sailing = Read-M1Metrics $metricsHandle -Split
    $volley = Read-M2Load "fire(true)"
    if ($FullTier) {
      $report.c3.keyboard = Invoke-M2Steering W $volley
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
    if ($FullTier) {
      Move-C3Ship A 120 67
      Save-M2Checkpoint steeringComplete
    }
    $aim = Read-M2Load "aim($($FullTier.ToString().ToLowerInvariant()))"
    Save-M2Checkpoint aimRequested
    # 八船局实连船与最近的对手互射，约 12 秒后首批沉船。在拍照前完成同一航次的两次操船。
    if ($FullTier -and $size -eq $smallFleetShips) { Confirm-M2Steering @steering }
    $impact = Wait-Duel {
      $view = Read-M2View -Sample $aim
      if ([int]$view.damageTexts -gt 0 -and $view.sample -ne "none") { return $view }
    } "客户端缺少有效受击与飘字" 60
    Save-M2Checkpoint impactReceived
    Confirm-M2VolleyHit $impact.sample
    Save-M2Checkpoint impactMatched
    Save-C3Step impact $impact
    $impactTimeout = 60 + [Math]::Ceiling([double]$aim.aimWaitSeconds)
    $autoImpact = Wait-Duel {
      $view = Read-M2View
      if ($view.latest -cnotmatch '^[a-zA-Z0-9_:{}.-]+$') { throw "自瞄受击标识异常" }
      $matchHit = Read-M2Load "read('$($view.latest)')"
      if ($matchHit.autoMatched -eq "true") {
        $report.c3.autoHit = $view.latest
        return $view
      }
    } "缺少双端一致的自瞄命中" $impactTimeout
    Save-M2Checkpoint autoMatched
    Save-C3Step autoImpact $autoImpact
    if ($FullTier -and $size -gt $smallFleetShips) { Confirm-M2Steering @steering }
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
    if ($FullTier -and $report.c3.steering.Count -ne 2) { throw "持续交火操船回执不完整" }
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
          if ($view.idleCannon -ne "0" -or $view.idleTorpedo -ne "0" -or
              $view.idleShips -ne "0" -or $view.idleEffects -ne "0") {
            $report.waitingPool = $view
          }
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
              $report.lateHits[$field] = @{
                matched = $checked.matched; volleyMatched = $checked.volleyMatched; autoMatched = $checked.autoMatched
              }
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
  $report.c3.passed = $closed.capacity -eq "$baselineCapacity" -and $closed.occupied -eq "1" -and $closed.error -eq "none"
  Assert-M2SteadyReadBudget
}
