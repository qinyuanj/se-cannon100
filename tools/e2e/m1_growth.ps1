# 探针在 Studio 的隔离键中异步提交。重复注入同一局只读回当前阶段。
function Read-GrowthResult([string]$File, [string]$Prefix, [string]$Success) {
  $deadline = [DateTime]::UtcNow.AddSeconds(60)
  do {
    $res = Invoke-Probe server (Join-Path $scriptDir $File)
    $line = $res.text.Trim()
    if (-not $res.ok -or -not $line.StartsWith("$Prefix ")) { throw "$File 回执无效 $line" }
    $report.growth[$Prefix] = $line
    Save-Report
    if ($line.Contains($Success)) { return $line }
    if ($line -match "ok=false|stage=failed") { throw "$File 失败 $line" }
    Start-Sleep -Milliseconds 400
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "$File 回读超时 $line"
}

function Invoke-Growth {
  $report.growth = [ordered]@{ passed = $false }
  $report.phase = "growth_migration"
  Save-Report
  $legacy = Read-GrowthResult m1_profile_probe.lua M1_PROFILE_PROBE "ok=true"
  if (-not $legacy.Contains("M1_PROFILE_RAW ") -or -not $legacy.Contains("M1_PROFILE_AFTER ")) {
    throw "旧档原始形状或升级读回记录缺失"
  }
  if (-not $legacy.Contains("M1_PROFILE_SHOP valid=true autoAim=1 packs=2 diamond=275")) {
    throw "缺少重进后的商店权益与余额回执"
  }
  $report.phase = "growth_sail"
  $result = Read-GrowthResult m2_growth_probe.lua M2_GROWTH "stage=complete passed=true"
  $server = Read-ProbeFields $result M2_GROWTH
  if ($server.source -cne "m1_ledger" -or $server.rewards -cne "simulated" -or $server.chestRow -ne "2" -or
      $server.m1Balances -cne "300,200,260,320" -or $server.restored -notmatch '^2,0,320,1,10,\d+$' -or
      $server.load1 -cne $server.restored -or $server.load2 -cne $server.restored -or
      $server.oldReward -cne $server.restored) {
    throw "M1 逐笔余额、跨阶段回读或旧奖励重放异常 $result"
  }
  if ($server.learn27Xp -cne "37.5,75.0,175.0" -or $server.relearn27Xp -cne $server.learn27Xp) {
    throw "两笔 25% 宝箱经验或降阶后的再次升级异常 $result"
  }
  if ($server.disabledHull -cne "10.000,3,80,5" -or $server.enabledHull -cne "13.000,4,80,5") {
    throw "隔离档建船后的位移或开火参数异常 $result"
  }
  $preview = Invoke-Probe client (Join-Path $scriptDir "m2_growth_probe.lua")
  if (-not $preview.ok) { throw "客户端属性预览失败 $($preview.text)" }
  $report.growth.preview = $preview.text.Trim()
  $client = Read-ProbeFields $report.growth.preview M2_PREVIEW
  if ($client.build -cne $server.build -or $server.upgrade -cne "20,2,700,13,4,80,5" -or
      $client.upgrade -cne $server.upgrade) {
    throw "双端余额、舰体、生命、航速、炮数、伤害或装填有误 $result $($preview.text)"
  }
  $report.growth.passed = $true
  Save-Report
}
