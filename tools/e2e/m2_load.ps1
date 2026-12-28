# 由 m0_smoke.ps1 -Scenario Load8/Load32/Load64/Load100 调用。
function Read-M2Load([string]$Command = "read()") {
  $line = Invoke-DuelCode server "return require('server.main').loadProbe.$Command"
  $sample = Read-ProbeFields $line M2_LOAD
  if ($sample.run -cne $report.runtime.server.run -or $sample.clients -ne "1") {
    throw "运行号或实连人数不匹配 $line"
  }
  if ($sample.error -ne "none" -and $sample.phase -ne "stopped") { throw "负载调度失败 $line" }
  return $sample
}

function Invoke-M2Load {
  $size = [int]$Scenario.Substring(4)
  Start-C3Helm
  Move-C3Ship A 123.5 64
  Read-DuelProbe server m2_load_probe | Out-Null
  try {
    Read-M2Load "start($size)" | Out-Null
    $formed = Wait-Duel {
      $sample = Read-M2Load
      if ($sample.phase -eq "formed") { return $sample }
      $report.load = $sample
      Save-Report
      Start-Sleep -Seconds 1
    } "分泊出港未完成" 420
    Save-C3Step formed $formed
    foreach ($key in "outside","ships","units","capacity","occupied") {
      if ([int]$formed[$key] -ne $size) { throw "集结时 $key 异常 $($formed[$key])" }
    }
    $volley = Read-M2Load "fire()"
    Save-C3Step volley $volley
    if ([int]$volley.volleyShips -ne $size -or [int]$volley.volleyPlayers -ne 1 -or
        [int]$volley.cannon -ne 3 * $size -or [int]$volley.torpedo -ne $size) {
      throw "初始舰齐射数不符"
    }
    $firing = Wait-Duel {
      $sample = Read-M2Load
      if ([int]$sample.enabled -eq $size -and [double]$sample.combat -ge 12) { return $sample }
      Start-Sleep -Milliseconds 500
    } "自瞄交火未完成" 60
    Save-C3Step firing $firing
    foreach ($key in "autoCannon","autoTorpedo","hits","battleSteps") {
      if ([int]$firing[$key] -le 0) { throw "自瞄交火缺少 $key" }
    }
  } finally {
    Read-M2Load "stop()" | Out-Null
    $closed = Wait-Duel {
      $sample = Read-M2Load
      if ($sample.cleaned -eq "true") { return $sample }
      $report.load = $sample
      Save-Report
      Start-Sleep -Milliseconds 500
    } "清场未完成" 90
    Save-C3Step cleared $closed
  }
  $report.load = $closed
  $report.c3.passed = $closed.capacity -eq "2" -and $closed.occupied -eq "1" -and $closed.error -eq "none"
}
