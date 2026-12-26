# 在单人新航次中使用游戏输入，检查权威位姿、双端进度与靠岸距离。
function Read-ShipPose([string]$Platform) {
  $probe = Invoke-Probe -Platform $Platform -FilePath (Join-Path $scriptDir "voyage_probe.lua")
  if (-not $probe.ok) { throw "试航 $Platform 探针失败 $($probe.text)" }
  $pose = Read-ProbeFields $probe.text "M0_POSE"
  if ($pose.entry -cne $serverEntry -or $pose.voyage -cne $serverVoyage) { throw "试航期间入场或航次发生变化" }
  foreach ($field in @("x", "z", "progress", "deck")) {
    if (-not $pose.ContainsKey($field)) { throw "试航回执缺少 $field" }
  }
  return $pose
}

function Send-ShipInput([string]$Key, [int]$DurationMs) {
  $settleAfterReleaseMs = 200
  $press = Invoke-CliJson -CliArgs @("input", "key", $Key, "--hold-ms", "$DurationMs")
  if (-not $press.Data.success -or -not $press.Data.released) { throw "按键 $Key 未完成" }
  Start-Sleep -Milliseconds $settleAfterReleaseMs
}

function Move-ShipAxis([string]$Axis, [double]$Target) {
  $maxCorrections = 7
  $arrivalToleranceMeters = 0.85
  $releaseDelayMs = 33
  $minKeyHoldMs = 40.0
  $maxKeyHoldMs = 4000.0
  $keys = if ($Axis -eq "x") { @("W", "S") } else { @("A", "D") }
  # 长直航分段按键，跨越港岛间距离的途中也回读权威位置。
  for ($attempt = 0; $attempt -le $maxCorrections; $attempt++) {
    $pose = Read-ShipPose "server"
    $distance = $Target - [double]$pose[$Axis]
    if ([Math]::Abs($distance) -lt $arrivalToleranceMeters) { return }
    if ($attempt -eq $maxCorrections) { break }
    # 按键释放在后续输入帧生效，预留约一帧，末次纠偏后仍需回读。
    $durationMs = [Math]::Round(1000 * [Math]::Abs($distance) / [double]$pose.speed) - $releaseDelayMs
    Send-ShipInput $keys[[int]($distance -gt 0)] ([Math]::Clamp($durationMs, $minKeyHoldMs, $maxKeyHoldMs))
  }
  throw "试航未到达 $Axis=$Target，实际值 $($pose[$Axis])"
}

function Save-ShipPose([string]$Label, [int]$ExpectedHeading = -1) {
  $positionToleranceMeters = 0.06
  $directionTolerance = 0.005
  $headingToleranceDegrees = 0.2
  $server = Read-ShipPose "server"
  $client = Read-ShipPose "client"
  $yaw = [double]$server.heading
  $rad = $yaw * [Math]::PI / 180
  if ($server.moving -ne "false" -or [Math]::Abs([double]$server.x - [double]$client.x) -gt $positionToleranceMeters -or
      [Math]::Abs([double]$server.z - [double]$client.z) -gt $positionToleranceMeters -or
      [Math]::Abs([Math]::Sin($rad) - [double]$client.dx) -gt $directionTolerance -or
      [Math]::Abs([Math]::Cos($rad) - [double]$client.dz) -gt $directionTolerance) {
    throw "$Label 双端位姿不一致或船仍在运动"
  }
  if ($ExpectedHeading -ge 0 -and [Math]::Abs(($yaw - $ExpectedHeading + 540) % 360 - 180) -gt $headingToleranceDegrees) {
    throw "$Label 船头朝向异常 $yaw"
  }
  $sample = [ordered]@{ label = $Label; server = $server; client = $client }
  $report.voyage.samples += $sample
  Save-Report
  if ([int]$server.passed -lt 4 -and ([int]$server.progress -ne $report.voyage.initial_progress -or
      [int]$client.progress -ne $report.voyage.initial_progress)) { throw "$Label 绕岛完成前进度已变化" }
  if ($Label -in @("checkpoint_0", "shore")) {
    $sample.screenshot = Capture-ValidShot "voyage_$Label.png"
    Save-Report
    if (-not $sample.screenshot.valid) { throw "$Label 截图无效" }
  }
}

function Invoke-Voyage {
  $turnHoldMs = 365
  $shoreOvershootMeters = 1
  $minShoreGapMeters = -0.02
  $maxShoreGapMeters = 0.4
  $start = Read-ShipPose "server"
  $route = $start.route.Split("|")
  if ($start.berth -ne "true" -or $start.passed -ne "0" -or $route.Count -ne 4 -or
      -not $start.approach -or [int]$start.delta -ne 1 -or [double]$start.speed -le 0) {
    throw "试航需要东港泊位上尚未通过检查点的新航次"
  }
  $report.voyage = [ordered]@{ passed = $false; initial_progress = [int]$start.progress; samples = @() }
  try {
    Save-ShipPose "berth"
    $keys = @("D", "S", "A", "W")
    for ($i = 0; $i -lt 4; $i++) {
      Send-ShipInput $keys[$i] $turnHoldMs
      Save-ShipPose "turn_$($i * 90)" ($i * 90)
    }

    # 先穿西北门，再沿岛西侧抵达北检查点，沿四个检查点组成的外接矩形行驶。
    $index = 0
    foreach ($point in $start.approach.Split("|")) {
      $x, $z = $point.Split(",")
      Move-ShipAxis "x" $x
      Move-ShipAxis "z" $z
      Save-ShipPose "approach_$index"
      if ([int]$report.voyage.samples[-1].server.passed -ne 0) { throw "出港途中提前通过检查点" }
      $index++
    }
    for ($i = 0; $i -le 4; $i++) {
      $x, $z = $route[$i % 4].Split(",")
      if ($i -eq 0 -or $i % 2 -eq 1) {
        Move-ShipAxis "x" $x
        Move-ShipAxis "z" $z
      } else {
        Move-ShipAxis "z" $z
        Move-ShipAxis "x" $x
      }
      Save-ShipPose "checkpoint_$i"
      $sample = $report.voyage.samples[-1]
      if ([int]$sample.server.passed -ne [Math]::Min(4, $i + 1)) { throw "检查点 $i 未通过" }
    }
    $expected = [int]$start.progress + [int]$start.delta
    if ([int]$sample.server.progress -ne $expected -or [int]$sample.client.progress -ne $expected) {
      throw "绕岛后双端进度未同步至 $expected"
    }
    $op = $sample.server.op
    if (-not $op -or $op -eq "none") { throw "缺少本次记账操作编号" }
    $travel = $sample.server.clearance
    if ($travel -eq "none" -or [double]$travel -le 0) { throw "北检查点未探到岛岸" }
    Send-ShipInput "A" ([Math]::Round(1000 * ([double]$travel + $shoreOvershootMeters) / [double]$start.speed))
    Save-ShipPose "shore"
    $gap = $report.voyage.samples[-1].server.clearance
    if ($null -eq $gap -or $gap -eq "none" -or [double]$gap -lt $minShoreGapMeters -or [double]$gap -gt $maxShoreGapMeters) {
      throw "冲岸停船间距异常 $gap"
    }
    Move-ShipAxis "z" $route[0].Split(",")[1]
    Save-ShipPose "return"
    $last = $report.voyage.samples[-1]
    if ($last.server.op -cne $op -or [int]$last.server.progress -ne $expected -or [int]$last.client.progress -ne $expected) {
      throw "返回北检查点后记账编号或进度发生变化"
    }
    $report.voyage.passed = $true
    Write-Host "[M0] 试航通过，进度 $($start.progress) → $expected，冲岸余量 $gap 米"
  } catch {
    Invoke-CliRaw -CliArgs @("input", "stop") -AllowFail | Out-Null
    throw
  }
}
