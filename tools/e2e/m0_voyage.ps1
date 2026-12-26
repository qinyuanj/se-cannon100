# 在单人新航次中使用游戏输入，检查权威位姿、双端进度与靠岸距离。
function Read-ShipPose([string]$Platform) {
  $probe = Invoke-Probe -Platform $Platform -FilePath (Join-Path $scriptDir "voyage_probe.lua")
  if (-not $probe.ok) { throw "试航 $Platform 探针失败 $($probe.text)" }
  $pose = Read-ProbeFields $probe.text "M0_POSE"
  if ($pose.voyage -ne $serverVoyage) { throw "试航期间航次发生变化" }
  foreach ($field in @("x", "z", "progress", "deck")) {
    if (-not $pose.ContainsKey($field)) { throw "试航回执缺少 $field" }
  }
  return $pose
}

function Send-ShipInput([string]$Key, [int]$DurationMs) {
  $press = Invoke-CliJson -CliArgs @("input", "key", $Key, "--hold-ms", "$DurationMs")
  if (-not $press.Data.success -or -not $press.Data.released) { throw "按键 $Key 未完成" }
  Start-Sleep -Milliseconds 200
}

function Move-ShipAxis([string]$Axis, [double]$Target) {
  $keys = if ($Axis -eq "x") { @("W", "S") } else { @("A", "D") }
  for ($attempt = 0; $attempt -le 4; $attempt++) {
    $pose = Read-ShipPose "server"
    $distance = $Target - [double]$pose[$Axis]
    if ([Math]::Abs($distance) -lt 0.85) { return }
    if ($attempt -eq 4) { break }
    # 按键释放在后续输入帧生效，预留约一帧，末次纠偏后仍需回读。
    $duration = [Math]::Round(1000 * [Math]::Abs($distance) / [double]$pose.speed) - 33
    Send-ShipInput $keys[[int]($distance -gt 0)] ([Math]::Max(40.0, $duration))
  }
  throw "试航未到达 $Axis=$Target，实际值 $($pose[$Axis])"
}

function Save-ShipPose([string]$Label, [int]$ExpectedHeading = -1) {
  $server = Read-ShipPose "server"
  $client = Read-ShipPose "client"
  $yaw = [double]$server.heading
  $rad = $yaw * [Math]::PI / 180
  if ($server.moving -ne "false" -or [Math]::Abs([double]$server.x - [double]$client.x) -gt 0.06 -or
      [Math]::Abs([double]$server.z - [double]$client.z) -gt 0.06 -or
      [Math]::Abs([Math]::Sin($rad) - [double]$client.dx) -gt 0.005 -or
      [Math]::Abs([Math]::Cos($rad) - [double]$client.dz) -gt 0.005) {
    throw "$Label 双端位姿不一致或船仍在运动"
  }
  if ($ExpectedHeading -ge 0 -and [Math]::Abs(($yaw - $ExpectedHeading + 540) % 360 - 180) -gt 0.2) {
    throw "$Label 船头朝向异常 $yaw"
  }
  $report.voyage.samples += [ordered]@{ label = $Label; server = $server; client = $client }
  Save-Report
}

function Invoke-Voyage {
  $start = Read-ShipPose "server"
  $route = $start.route.Split("|")
  if ($start.passed -ne "0" -or $route.Count -ne 4 -or [double]$start.speed -le 0) {
    throw "试航需要尚未通过检查点的 M0 新航次"
  }
  $report.voyage = [ordered]@{ passed = $false; initial_progress = [int]$start.progress; samples = @() }
  try {
    $keys = @("D", "S", "A", "W")
    for ($i = 0; $i -lt 4; $i++) {
      Send-ShipInput $keys[$i] 365
      Save-ShipPose "turn_$($i * 90)" ($i * 90)
    }

    # 沿四个检查点组成的外接矩形行驶，避免在相邻检查点之间斜穿岛体。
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
    Send-ShipInput "A" 2540
    Save-ShipPose "shore"
    $gap = $report.voyage.samples[-1].server.clearance
    if ($gap -eq "none" -or [double]$gap -lt -0.02 -or [double]$gap -gt 0.4) {
      throw "冲岸停船间距异常 $gap"
    }
    Move-ShipAxis "z" $route[0].Split(",")[1]
    Save-ShipPose "return"
    $report.voyage.passed = $true
    Write-Host "[M0] 试航通过，进度 $($start.progress) → $expected，冲岸余量 $gap 米"
  } catch {
    Invoke-CliRaw -CliArgs @("input", "stop") -AllowFail | Out-Null
    throw
  }
}
