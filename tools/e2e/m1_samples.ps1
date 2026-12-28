# m0_smoke.ps1 在 PC 正常首选 10 后调用 Invoke-C3Samples（$Scenario 为 Aim / AimBack / Gems）。
# 正式开关、核对、火炮按钮均走真实触摸点按；两件样品均经 entitlementLedger:reconcile_business_item
# 以隔离 platformQuery 入账并落同一 profileStore。探针钩子与机器人由本脚本 try/finally 清理，退出与日志归主线程。

function Invoke-C3AutoCall([string]$Platform, [string]$MethodExpr) {
  return Invoke-DuelCode $Platform "return require('${Platform}.main').autoAimProbe.$MethodExpr"
}

function Read-C3AutoServer {
  $line = Invoke-C3AutoCall server "read()"
  $fields = Read-ProbeFields $line "M1_AUTO_AIM_SERVER"
  if ($fields.ok -cne "true") { throw "服务端自瞄探针异常：$line" }
  return $fields
}

function Read-C3AutoClient {
  $line = Invoke-C3AutoCall client "read()"
  return Read-ProbeFields $line "M1_AUTO_AIM_CLIENT"
}

function Read-C3Lease {
  $line = Invoke-C3AutoCall server "lease_view()"
  return Read-ProbeFields $line "M1_AUTO_AIM_LEASE"
}

function Read-C3ContestServer([string]$Side) {
  $line = Invoke-DuelCode server "return require('server.main').contestProbe.read('$Side')"
  return Read-ProbeFields $line "M1_CONTEST"
}

function Read-C3AutoPositions {
  $line = Invoke-C3AutoCall client "positions()"
  return Read-ProbeFields $line "M1_AUTO_AIM_POS"
}

function Wait-C3([scriptblock]$Check, [string]$Label, [int]$Seconds = 12) {
  $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
  $ctx = @{ last = "尚未观测" }
  do {
    $hit = & $Check $ctx
    if ($hit) { return $hit }
    Start-Sleep -Milliseconds 200
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "C3 等待超时：$Label；最后观测 $($ctx.last)"
}

function Invoke-C3Async([string]$Call, [string]$Tag, [int]$Seconds = 40) {
  $start = Invoke-C3AutoCall server $Call
  if ($start -notmatch "status=pending") { throw "异步步骤未受理 $Call：$start" }
  $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
  $last = $start
  do {
    Start-Sleep -Milliseconds 200
    $line = Invoke-C3AutoCall server "poll()"
    $last = $line
    $fields = Read-ProbeFields $line "M1_AUTO_AIM_POLL"
    if ($fields.done -eq "false") { continue }
    if ($fields.tag -cne $Tag) { throw "异步回执标签不符，期望 $Tag，实际：$line" }
    if ($fields.execOk -cne "true") { throw "异步步骤执行失败 $Tag：$line" }
    $fields["raw"] = $line
    return $fields
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "异步步骤超时 $Call ($Tag)：$last"
}

function Invoke-C3Tap([string]$Point, [string]$Label) {
  if ($Point -notmatch '^\d+,\d+$') { throw "按钮坐标无效 $Label：$Point" }
  $x, $y = $Point.Split(",")
  $res = Invoke-CliJson @("input", "touch", $x, $y, "--phase", "tap")
  if (-not $res.Data -or $res.Data.success -ne $true) {
    throw "正式按钮点按失败 $Label ($Point)：$($res.Raw)"
  }
}

function Invoke-C3ToggleSwitch([bool]$Target, [string]$Label) {
  $before = Read-C3AutoServer
  $want = if ($Target) { "true" } else { "false" }
  if ($before.enabled -ceq $want) {
    throw "开关点击前置状态已等于目标 $Label enabled=$($before.enabled)"
  }
  $cBefore = Read-C3AutoClient
  if ($cBefore.canToggle -cne "true" -or $cBefore.buttonDisabled -cne "false") {
    throw "开关当前不可点击 $Label canToggle=$($cBefore.canToggle) disabled=$($cBefore.buttonDisabled)"
  }
  $callsBefore = [int]$cBefore.toggleCalls
  $pos = Read-C3AutoPositions
  Invoke-C3Tap $pos.toggle_px $Label
  $pair = Wait-C3 -Label "$Label enabled=$want" -Check {
    param($ctx)
    $s = Read-C3AutoServer
    $c = Read-C3AutoClient
    $ctx.last = "server.enabled=$($s.enabled) client.enabled=$($c.enabled) calls=$($c.toggleCalls) action=$($c.lastToggleAction) reason=$($c.lastToggleReason)"
    if ($s.enabled -ceq $want -and $c.enabled -ceq $want -and [int]$c.toggleCalls -gt $callsBefore) {
      return @{ server = $s; client = $c }
    }
    return $null
  }
  if ($pair.client.lastToggleAction -cne "send_auto_aim_toggle" -or $pair.client.lastToggleOp -ceq "none") {
    throw "开关未走正式发送路径 $Label action=$($pair.client.lastToggleAction) op=$($pair.client.lastToggleOp)"
  }
  return $pair
}

function Get-C3FireRows {
  $trace = Invoke-C3AutoCall server "trace(60)"
  $rows = @()
  foreach ($line in ($trace -split "`r?`n")) {
    if ($line.StartsWith("M1_AUTO_AIM_FIRE ")) { $rows += (Read-ProbeFields $line "M1_AUTO_AIM_FIRE") }
  }
  return $rows
}

function Get-C3WriteRows {
  $text = Invoke-DuelCode server "return require('server.main').contestProbe.writes()"
  $rows = @()
  foreach ($line in ($text -split "`r?`n")) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $parts = $line.Trim() -split "\s+"
    if ($parts.Count -lt 4) { throw "无法解析主档写入记录：$line" }
    $rows += [pscustomobject]@{
      account = $parts[0]; opType = $parts[1]; opId = $parts[2]; status = $parts[3]; raw = $line.Trim()
    }
  }
  return $rows
}

function Save-C3StepData([string]$Name, $Data, [string]$Screenshot = "") {
  $report.phase = "c3_$($report.c3.scenario)_$Name"
  if ($Screenshot) {
    $null = Save-C3Step -Name $Name -Data $Data -Screenshot $Screenshot
  } else {
    $null = Save-C3Step -Name $Name -Data $Data
  }
}

function Assert-C3ReadBack($Row, [string]$Diamond, [string]$Credited, [string]$Owned, [string]$Enabled, [string]$Label) {
  if ($Row.diamond -cne $Diamond -or $Row.credited -cne $Credited -or
      $Row.owned -cne $Owned -or $Row.enabled -cne $Enabled) {
    throw "主档无缓存回读不符 $Label，实测：$($Row.raw)"
  }
}

function Invoke-C3CleanupStep($Flags, [bool]$Completed) {
  $errors = @()
  try {
    $st = Get-EditorStatus
    if ($st.in_game_runtime -eq $true -and $st.play_session -ceq $report.play_session) {
      $sAutoSrv = if ($Flags.serverAuto) { "true" } else { "false" }
      $sAutoCli = if ($Flags.clientAuto) { "true" } else { "false" }
      $sContestSrv = if ($Flags.serverContest) { "true" } else { "false" }
      $sContestCli = if ($Flags.clientContest) { "true" } else { "false" }
      $sWeaponCli = if ($Flags.clientWeapon) { "true" } else { "false" }
      Invoke-DuelCode client @"
local m = require('client.main')
if $sAutoCli and m.autoAimProbe then pcall(function() m.autoAimProbe.stop() end) end
if $sContestCli and m.contestProbe then pcall(function() m.contestProbe.stop() end) end
if $sWeaponCli and m.weaponProbe then pcall(function() m.weaponProbe.stop() end) end
return 'client-stopped'
"@ | Out-Null
      Invoke-DuelCode server @"
local m = require('server.main')
local c = m.contestProbe
if $sAutoSrv and m.autoAimProbe then pcall(function() m.autoAimProbe.stop() end) end
if c and $sContestSrv and c.place then pcall(function() c.place('A', 181.5, 0, 270) end) end
return 'server-prepared'
"@ | Out-Null
      if ($Flags.serverContest) {
        $null = Wait-C3 -Label "清理乙机器人与租约" -Seconds 25 -Check {
          param($ctx)
          $line = Invoke-DuelCode server "local m=require('server.main') local p=m.contestProbe return p and p.stop() or 'cleaned'"
          $ctx.last = $line
          if ($line -ceq "cleaned" -or $line.Contains(" clean=true ")) { return $true }
          return $null
        }
      }
      $occupied = Wait-C3 -Label "泊位与船体释放" -Seconds 10 -Check {
        param($ctx)
        $line = Invoke-DuelCode server "local r=require('server.main').runtime return tostring(r.registry.occupiedCapacity) .. ':' .. tostring(#require('server.main').shipBody:list_ship_poses())"
        $ctx.last = $line
        if ($line -eq "1:1") { return $line }
        return $null
      }
      $report.c3["cleanup"] = $occupied
    } else {
      $report.c3["cleanup"] = "session_not_running"
    }
  } catch {
    $errors += [string]$_
  }
  if ($errors.Count -gt 0) {
    $report.c3["cleanupError"] = ($errors -join "; ")
    if ($Completed) { throw ($errors -join "; ") }
  }
}

function Invoke-C3ScenarioAim([string]$ScopeName) {
  $db0 = Invoke-C3Async "read_back()" "read_back"
  Assert-C3ReadBack $db0 "0" "0" "false" "false" "Aim 初始全新档"
  $s0 = Read-C3AutoServer
  if ($s0.owned -cne "false" -or $s0.enabled -cne "false") { throw "Aim 初始服务端权益非空：$($s0 | ConvertTo-Json -Compress)" }
  $c0 = Wait-C3 -Label "商店初始就绪" -Check {
    param($ctx)
    $c = Read-C3AutoClient
    $ctx.last = "owned=$($c.owned) enabled=$($c.enabled) recovery=$($c.recovery) uiDiamond=$($c.uiDiamond) status=$($c.statusLabel)"
    if ($c.recovery -eq "ready" -and $c.owned -eq "false" -and $c.uiDiamond -eq "0") { return $c }
    return $null
  }
  if ($c0.canToggle -cne "false" -or $c0.buttonDisabled -cne "true" -or $c0.buyDisabled -cne "true") {
    throw "未持有自瞄按钮门禁不符：canToggle=$($c0.canToggle) buttonDisabled=$($c0.buttonDisabled) buyDisabled=$($c0.buyDisabled)"
  }
  Save-C3StepData "fresh_domain" ([ordered]@{
    scope = $ScopeName; entry = $serverEntry; voyage = $serverVoyage
    diamond = $db0.diamond; credited = $db0.credited; statusLabel = $c0.statusLabel
  })

  $pos = Read-C3AutoPositions
  Invoke-C3Tap $pos.toggle_px "未持有自瞄开关"
  $cUnowned = Wait-C3 -Label "未持有点按返回" -Check {
    param($ctx)
    $c = Read-C3AutoClient
    $ctx.last = "calls=$($c.toggleCalls) action=$($c.lastToggleAction) reason=$($c.lastToggleReason)"
    if ([int]$c.toggleCalls -gt [int]$c0.toggleCalls) { return $c }
    return $null
  }
  if ($cUnowned.lastToggleAction -cne "blocked" -or $cUnowned.lastToggleReason -cne "entitlement_not_owned") {
    throw "未持有开关回执不符：action=$($cUnowned.lastToggleAction) reason=$($cUnowned.lastToggleReason)"
  }
  # 另发直接开启请求验证服务端权威拒绝，不依赖客户端按钮拦截。
  Invoke-DuelCode client @'
local m = require('client.main')
local ss = m.runtime.syncState.currentSnapshot
local proto = require('common.m0.protocol')
m.runtime:send_message(proto.build_auto_aim_toggle_request({
  entryId = ss.entryId, connectionEpoch = ss.connectionEpoch or 1, enabled = true, operationId = 'c3_unowned_direct_1'
}))
return 'sent'
'@ | Out-Null
  Start-Sleep -Milliseconds 700
  $sUnowned = Read-C3AutoServer
  $leaseUnowned = Read-C3Lease
  if ($sUnowned.owned -cne "false" -or $sUnowned.enabled -cne "false" -or $leaseUnowned.enabled -cne "false") {
    throw "未持有另发开启未被服务端拒绝：server.enabled=$($sUnowned.enabled) lease.enabled=$($leaseUnowned.enabled)"
  }
  Save-C3StepData "unowned_rejected" ([ordered]@{
    action = $cUnowned.lastToggleAction; reason = $cUnowned.lastToggleReason
    toggleCalls = [int]$cUnowned.toggleCalls; directOp = "c3_unowned_direct_1"
    serverEnabled = $sUnowned.enabled; leaseEnabled = $leaseUnowned.enabled
  }) -Screenshot "c3_$($report.c3.scenario)_unowned.png"

  $unlock = Invoke-C3Async "inject_auto_aim()" "inject_auto_aim"
  if ($unlock.ok -cne "true" -or $unlock.outcome -cne "granted" -or $unlock.basis -cne "has_commodity_permanent" -or
      $unlock.sessionOwned -cne "true" -or $unlock.sessionEnabled -cne "true" -or
      $unlock.autoCredited -cne "1" -or $unlock.diamondBal -cne "0") {
    throw "自瞄隔离永久权益入账不符：$($unlock.raw)"
  }
  $dbUnlock = Invoke-C3Async "read_back()" "read_back"
  Assert-C3ReadBack $dbUnlock "0" "0" "true" "true" "自瞄解锁后 DB"
  $cOwned = Wait-C3 -Label "客户端收到自瞄权益" -Check {
    param($ctx)
    $c = Read-C3AutoClient
    $ctx.last = "owned=$($c.owned) enabled=$($c.enabled) status=$($c.statusLabel) label=$($c.labelText)"
    if ($c.owned -eq "true" -and $c.enabled -eq "true" -and $c.canToggle -eq "true" -and $c.buttonDisabled -eq "false") { return $c }
    return $null
  }
  if ($cOwned.statusLabel -cne "已拥有" -or $cOwned.labelText -cne "自瞄:_已拥有") {
    throw "自瞄解锁后界面文案不符：$($cOwned.statusLabel) $($cOwned.labelText)"
  }
  Save-C3StepData "permanent_unlock" ([ordered]@{
    outcome = $unlock.outcome; basis = $unlock.basis; autoCredited = [int]$unlock.autoCredited
    diamondUnchanged = [int]$unlock.diamondBal; labelText = $cOwned.labelText
  }) -Screenshot "c3_$($report.c3.scenario)_unlocked.png"

  $off1 = Invoke-C3ToggleSwitch $false "首次关闭自瞄"
  $dbOff1 = Invoke-C3Async "read_back()" "read_back"
  Assert-C3ReadBack $dbOff1 "0" "0" "true" "false" "首次关闭自瞄后 DB"
  $recheck = Invoke-C3Async "inject_auto_aim()" "inject_auto_aim"
  if ($recheck.outcome -cne "already_owned_noop" -or $recheck.sessionEnabled -cne "false") {
    throw "重查永久权益不应覆写关闭偏好：$($recheck.raw)"
  }
  $leaseRecheck = Read-C3Lease
  if ($leaseRecheck.enabled -cne "false" -or $leaseRecheck.owned -cne "true" -or $leaseRecheck.autoCredited -cne "1") {
    throw "重查后租约偏好或份数异常：enabled=$($leaseRecheck.enabled) autoCredited=$($leaseRecheck.autoCredited)"
  }
  Save-C3StepData "toggle_off_preserved" ([ordered]@{
    dbEnabled = $dbOff1.enabled; regrantOutcome = $recheck.outcome; leaseEnabled = $leaseRecheck.enabled
    toggleOp = $off1.client.lastToggleOp
  })

  $null = Invoke-C3ToggleSwitch $true "再次开启自瞄"
  Invoke-C3AutoCall server 'set_stage("d40")' | Out-Null
  Invoke-C3AutoCall client 'set_stage("d40")' | Out-Null
  Invoke-DuelCode server "local c=require('server.main').contestProbe c.place('A',120,60,270) return c.place('B',80,60,90)" | Out-Null
  Invoke-DuelCode client "pcall(function() game:GetService('CameraService').LiveCamera.Yaw = 270 end) return 'cam'" | Out-Null
  $sD40 = Read-C3AutoServer
  if ([double]$sD40.cannonRange -ge 40 -or [double]$sD40.torpedoRange -le 40) {
    throw "40 米射位不在炮雷射程分界之间：cannonRange=$($sD40.cannonRange) torpedoRange=$($sD40.torpedoRange)"
  }
  $d40 = Wait-C3 -Label "40 米自动鱼雷命中" -Seconds 15 -Check {
    param($ctx)
    $bot = Read-C3ContestServer "B"
    $rows = @(Get-C3FireRows | Where-Object { $_.stage -eq "d40" -and $_.kind -eq "auto" })
    $torp = @($rows | Where-Object { $_.weapon -eq "torpedo" -and $_.acc -eq "true" })
    $ctx.last = "botHp=$($bot.hp) torpAccepted=$($torp.Count) autoRows=$($rows.Count)"
    if ($torp.Count -ge 1 -and [double]$bot.hp -lt 500) { return @{ bot = $bot; rows = $rows; torp = $torp } }
    return $null
  }
  $cannonAuto = @($d40.rows | Where-Object { $_.weapon -eq "cannon" })
  if ($cannonAuto.Count -ne 0 -or [double]$d40.bot.hp -ne 400) {
    throw "40 米自瞄武器选择或伤害异常：botHp=$($d40.bot.hp) autoCannonRows=$($cannonAuto.Count)"
  }
  Save-C3StepData "auto_torpedo_40m" ([ordered]@{
    botHp = $d40.bot.hp; torpedoAutoAccepted = $d40.torp.Count; cannonAutoRows = $cannonAuto.Count
    cannonRange = [double]$sD40.cannonRange; torpedoRange = [double]$sD40.torpedoRange
    salvo = $d40.torp[0].salvo
  }) -Screenshot "c3_$($report.c3.scenario)_d40.png"

  Invoke-DuelCode server "local c=require('server.main').contestProbe c.place('B',181.5,0,270) return c.place('A',120,60,270)" | Out-Null
  $null = Wait-C3 -Label "两件武器装填归零" -Seconds 16 -Check {
    param($ctx)
    $s = Read-C3AutoServer
    $ctx.last = "cannonCd=$($s.cannonCd) torpedoCd=$($s.torpedoCd) enabled=$($s.enabled)"
    if ($s.enabled -eq "true" -and [double]$s.cannonCd -le 0 -and [double]$s.torpedoCd -le 0) { return $s }
    return $null
  }
  Invoke-C3AutoCall server 'set_stage("manual")' | Out-Null
  $arm = Read-ProbeFields (Invoke-C3AutoCall server "arm_manual_target(96, 60, 90)") "M1_AUTO_AIM_ARM"
  if ($arm.active -cne "true") { throw "同帧靶位监听未挂上：$($arm | ConvertTo-Json -Compress)" }
  $w = Wait-C3 -Label "出港后正式火炮控件就绪" -Check {
    param($ctx)
    $g = Read-ProbeFields (Read-DuelProbe client m1_weapon_probe) "M1_A3"
    $ctx.last = "inHarbor=$($g.inHarbor) hp=$($g.hp) entryMatch=$($g.entry -ceq $serverEntry)"
    if ($g.entry -cne $serverEntry) { throw "武器控件入场号变化：$($g.entry)" }
    if ($g.inHarbor -eq "false" -and $g.cannon_px -match '^\d+,\d+$') { return $g }
    return $null
  }
  Invoke-C3Tap $w.cannon_px "正式火炮按钮"
  $sameStep = Wait-C3 -Label "同帧手动炮与自动雷受理" -Seconds 10 -Check {
    param($ctx)
    $rows = @(Get-C3FireRows | Where-Object { $_.stage -eq "manual" -and $_.acc -eq "true" })
    $mc = $rows | Where-Object { $_.kind -eq "manual" -and $_.weapon -eq "cannon" } | Select-Object -First 1
    $at = $rows | Where-Object { $_.kind -eq "auto" -and $_.weapon -eq "torpedo" } | Select-Object -First 1
    $ctx.last = "manualCannon=$($null -ne $mc) autoTorp=$($null -ne $at) rows=$($rows.Count)"
    if ($mc -and $at) { return @{ mc = $mc; at = $at } }
    return $null
  }
  $mst = Read-ProbeFields (Invoke-C3AutoCall server "manual_status()") "M1_AUTO_AIM_MANUAL"
  if ($sameStep.mc.now -cne $sameStep.at.now -or [math]::Abs([double]$mst.placedAt - [double]$sameStep.mc.now) -gt 0.2 -or
      $mst.op -cne $sameStep.mc.op -or $sameStep.mc.salvo -ceq $sameStep.at.salvo) {
    throw "同帧手动炮与自动雷对账不符：mcNow=$($sameStep.mc.now) autoNow=$($sameStep.at.now) placedAt=$($mst.placedAt) manualOp=$($mst.op) mcOp=$($sameStep.mc.op)"
  }
  $bHit = Wait-C3 -Label "同帧射击扣血" -Check {
    param($ctx)
    $b = Read-C3ContestServer "B"
    $ctx.last = "botHp=$($b.hp)"
    if ([double]$b.hp -lt 500) { return $b }
    return $null
  }
  $cCd = Wait-C3 -Label "快照带回双武器装填截止" -Check {
    param($ctx)
    $c = Read-C3AutoClient
    $nowServer = [double](Read-C3ContestServer "A").time
    $ctx.last = "snapC=$($c.snapCannonCd) snapT=$($c.snapTorpedoCd) now=$nowServer"
    if ([double]$c.snapCannonCd -gt $nowServer -and [double]$c.snapTorpedoCd -gt $nowServer) { return $c }
    return $null
  }
  Save-C3StepData "manual_auto_same_step" ([ordered]@{
    now = $sameStep.mc.now; placedAt = $mst.placedAt; manualOp = $sameStep.mc.op; autoOp = $sameStep.at.op
    manualSalvo = $sameStep.mc.salvo; autoSalvo = $sameStep.at.salvo; botHp = $bHit.hp
  }) -Screenshot "c3_$($report.c3.scenario)_manual_auto.png"

  $nextCannon = Wait-C3 -Label "下一轮自动火炮受理" -Seconds 10 -Check {
    param($ctx)
    $rows = @(Get-C3FireRows | Where-Object {
      $_.stage -eq "manual" -and $_.kind -eq "auto" -and $_.weapon -eq "cannon" -and $_.acc -eq "true" -and
      [double]$_.now -gt [double]$sameStep.mc.now
    })
    $ctx.last = "nextAutoCannonCount=$($rows.Count)"
    if ($rows.Count -ge 1) { return $rows[0] }
    return $null
  }
  $nextGap = [double]$nextCannon.now - [double]$sameStep.mc.now
  Invoke-DuelCode server "return require('server.main').contestProbe.place('B',181.5,0,270)" | Out-Null
  if ($nextGap -lt 5.5 -or $nextGap -gt 8.0) { throw "下一轮自动火炮间隔偏离装填周期：gap=$nextGap" }
  Save-C3StepData "next_auto_cannon" ([ordered]@{ intervalSec = [math]::Round($nextGap, 3); op = $nextCannon.op; salvo = $nextCannon.salvo })

  $null = Invoke-C3ToggleSwitch $false "钻石序列前关闭自瞄"
  $writesBefore = @(Get-C3WriteRows).Count
  $d1 = Invoke-C3Async "diamond_step(1)" "diamond_step_1"
  $d2 = Invoke-C3Async "diamond_step(2)" "diamond_step_2"
  $d2Again = Invoke-C3Async "diamond_step(2)" "diamond_step_2"
  if ($d1.delta -ne "100" -or $d1.bal -ne "100" -or $d1.credited -ne "1" -or
      $d2.delta -ne "100" -or $d2.bal -ne "200" -or $d2.credited -ne "2" -or
      $d2Again.delta -ne "0" -or $d2Again.outcome -cne "already_credited_noop" -or $d2Again.bal -ne "200") {
    throw "钻石累计入账或同值重放异常：d1=$($d1.raw) d2=$($d2.raw) again=$($d2Again.raw)"
  }
  $sp1 = Invoke-C3Async 'spend_diamonds(100,"c1_spend_1")' "spend_diamonds"
  $sp2 = Invoke-C3Async 'spend_diamonds(100,"c1_spend_1")' "spend_diamonds"
  if ($sp1.ok -cne "true" -or $sp1.replay -cne "false" -or $sp1.diamond -ne "100" -or
      $sp2.ok -cne "true" -or $sp2.replay -cne "true" -or $sp2.mutated -cne "false" -or $sp2.diamond -ne "100") {
    throw "100 钻石同号重放异常：sp1=$($sp1.raw) sp2=$($sp2.raw)"
  }
  $dbD = Invoke-C3Async "read_back()" "read_back"
  Assert-C3ReadBack $dbD "100" "2" "true" "false" "钻石扣款重放后 DB"
  $cD = Wait-C3 -Label "客户端钻石与累计同步" -Check {
    param($ctx)
    $c = Read-C3AutoClient
    $ctx.last = "ui=$($c.uiDiamond) snap=$($c.snapDiamond) credited=$($c.diamondCredited) owned=$($c.owned) enabled=$($c.enabled)"
    if ($c.uiDiamond -eq "100" -and $c.snapDiamond -eq "100" -and $c.diamondCredited -eq "2" -and $c.enabled -eq "false") { return $c }
    return $null
  }
  $leaseD = Read-C3Lease
  if ($leaseD.autoCredited -ne "1" -or $leaseD.credited -ne "2" -or $leaseD.diamond -ne "100") {
    throw "两件样品租约累计串账：autoCredited=$($leaseD.autoCredited) diamondCredited=$($leaseD.credited) diamond=$($leaseD.diamond)"
  }
  $wNew = @(@(Get-C3WriteRows) | Select-Object -Skip $writesBefore | Where-Object { $_.account -eq "A" })
  $creditLines = @($wNew | Where-Object { $_.opType -eq "diamond_100_cumulative_credit" -and $_.status -eq "committed" })
  $spendLines = @($wNew | Where-Object { $_.opType -eq "diamond_spend" -and $_.opId -eq "c1_spend_1" })
  $autoLines = @($wNew | Where-Object { $_.opType -eq "auto_aim_permanent_unlock" })
  if ($creditLines.Count -ne 2 -or $spendLines.Count -ne 2 -or
      $spendLines[0].status -cne "committed" -or $spendLines[1].status -cne "replay" -or $autoLines.Count -ne 0) {
    throw "钻石写入流水笔数或重放状态异常：credits=$($creditLines.Count) spends=$($spendLines | ForEach-Object { $_.status }) autoWrites=$($autoLines.Count)"
  }
  Save-C3StepData "diamond_100_replay" ([ordered]@{
    credited = [int]$leaseD.credited; autoCredited = [int]$leaseD.autoCredited
    diamond = [int]$leaseD.diamond; spendFirst = $spendLines[0].status; spendSecond = $spendLines[1].status
    uiDiamond = [int]$cD.uiDiamond; diamondStatus = $cD.diamondStatus
  }) -Screenshot "c3_$($report.c3.scenario)_diamond100.png"
}

function Invoke-C3ScenarioAimBack([string]$ScopeName) {
  $dbInit = Invoke-C3Async "read_back()" "read_back"
  Assert-C3ReadBack $dbInit "100" "2" "true" "false" "重进后无缓存主档"
  $leaseInit = Read-C3Lease
  if ($leaseInit.autoCredited -ne "1") { throw "重进后永久自瞄份数异常：$($leaseInit.autoCredited)" }
  $sInit = Read-C3AutoServer
  if ($sInit.owned -cne "true" -or $sInit.enabled -cne "false" -or $sInit.entry -cne $serverEntry) {
    throw "重进后服务端自瞄状态或入场不符：owned=$($sInit.owned) enabled=$($sInit.enabled) entry=$($sInit.entry)"
  }
  $cInit = Wait-C3 -Label "重进客户端权益同步" -Check {
    param($ctx)
    $c = Read-C3AutoClient
    $ctx.last = "owned=$($c.owned) enabled=$($c.enabled) ui=$($c.uiDiamond) credited=$($c.diamondCredited) status=$($c.statusLabel)"
    if ($c.owned -eq "true" -and $c.enabled -eq "false" -and $c.uiDiamond -eq "100" -and
        $c.diamondCredited -eq "2" -and $c.recovery -eq "ready") { return $c }
    return $null
  }
  Save-C3StepData "back_restored" ([ordered]@{
    scope = $ScopeName; entry = $serverEntry; diamond = [int]$leaseInit.diamond; credited = [int]$leaseInit.credited
    autoCredited = [int]$leaseInit.autoCredited; owned = $true; enabled = $false; statusLabel = $cInit.statusLabel
  }) -Screenshot "c3_$($report.c3.scenario)_restored.png"

  $null = Invoke-C3AutoCall client "hold_shop_sync()"
  $cHeldPre = Read-C3AutoClient
  if ($cHeldPre.reconcileDisabled -cne "false") { throw "核对按钮处于禁用状态：disabled=$($cHeldPre.reconcileDisabled)" }
  $pos = Read-C3AutoPositions
  Invoke-C3Tap $pos.reconcile_px "正式核对按钮"
  $cPending = Wait-C3 -Label "商店同步暂留后核对中" -Check {
    param($ctx)
    $c = Read-C3AutoClient
    $ctx.last = "reconciling=$($c.reconciling) held=$($c.heldCount) status=$($c.statusLabel) label=$($c.labelText)"
    if ($c.reconciling -eq "true" -and [int]$c.heldCount -ge 1 -and $c.statusLabel -eq "核对中") { return $c }
    return $null
  }
  if ($cPending.labelText -cne "自瞄:_核对中") { throw "核对中文案不符：$($cPending.labelText)" }
  Save-C3StepData "reconcile_pending" ([ordered]@{
    reconciling = $true; heldCount = [int]$cPending.heldCount; statusLabel = $cPending.statusLabel; labelText = $cPending.labelText
  }) -Screenshot "c3_$($report.c3.scenario)_pending.png"

  $rel = Read-ProbeFields (Invoke-C3AutoCall client "release_shop_sync()") "M1_AUTO_AIM_RELEASE"
  if ([int]$rel.replayed -lt 1) { throw "放行暂存商店同步包数异常：$($rel | ConvertTo-Json -Compress)" }
  $cReleased = Wait-C3 -Label "放行后恢复已拥有" -Check {
    param($ctx)
    $c = Read-C3AutoClient
    $ctx.last = "reconciling=$($c.reconciling) status=$($c.statusLabel) owned=$($c.owned)"
    if ($c.reconciling -eq "false" -and $c.statusLabel -eq "已拥有" -and $c.owned -eq "true" -and $c.uiDiamond -eq "100") { return $c }
    return $null
  }
  $dbRel = Invoke-C3Async "read_back()" "read_back"
  Assert-C3ReadBack $dbRel "100" "2" "true" "false" "核对放行后 DB"
  Save-C3StepData "reconcile_released" ([ordered]@{
    replayed = [int]$rel.replayed; statusLabel = $cReleased.statusLabel; labelText = $cReleased.labelText
    diamond = [int]$dbRel.diamond; credited = [int]$dbRel.credited
  })

  $w = Read-ProbeFields (Read-DuelProbe client m1_weapon_probe) "M1_A3"
  $on = Invoke-C3ToggleSwitch $true "重进后正式开启"
  if ($on.client.lastToggleOp -notlike "$($w.run):*") {
    throw "重进开关操作号未使用新客户端运行号：op=$($on.client.lastToggleOp) run=$($w.run)"
  }
  Save-C3StepData "back_toggle_on" ([ordered]@{
    enabled = $true; op = $on.client.lastToggleOp; run = $w.run
  }) -Screenshot "c3_$($report.c3.scenario)_on.png"
  $null = Invoke-C3ToggleSwitch $false "重进后正式关闭"

  $spReplay = Invoke-C3Async 'spend_diamonds(100,"c1_spend_1")' "spend_diamonds"
  if ($spReplay.ok -cne "true" -or $spReplay.replay -cne "true" -or $spReplay.mutated -cne "false" -or $spReplay.diamond -ne "100") {
    throw "重进后跨局重放原扣款号未命中幂等：$($spReplay.raw)"
  }
  $dReplay = Invoke-C3Async "diamond_step(2)" "diamond_step_2"
  if ($dReplay.delta -ne "0" -or $dReplay.outcome -cne "already_credited_noop" -or $dReplay.bal -ne "100") {
    throw "重进后累计钻石重报重复入账：$($dReplay.raw)"
  }
  $dbFinal = Invoke-C3Async "read_back()" "read_back"
  Assert-C3ReadBack $dbFinal "100" "2" "true" "false" "重进最终 DB"
  $writeLines = @(Get-C3WriteRows | Where-Object { $_.opType -eq "diamond_spend" -and $_.opId -eq "c1_spend_1" })
  if ($writeLines.Count -ne 1 -or $writeLines[0].status -cne "replay") {
    throw "重进扣款写入流水未记 replay：$($writeLines.raw -join ' | ')"
  }
  Save-C3StepData "reentry_ledger_replay" ([ordered]@{
    spendReplay = $spReplay.replay; cumulativeDelta = [int]$dReplay.delta
    diamond = [int]$dbFinal.diamond; credited = [int]$dbFinal.credited; enabled = $dbFinal.enabled
  }) -Screenshot "c3_$($report.c3.scenario)_final.png"
}

function Invoke-C3ScenarioGems([string]$ScopeName) {
  $db0 = Invoke-C3Async "read_back()" "read_back"
  Assert-C3ReadBack $db0 "0" "0" "false" "false" "Gems 独立新域初始档"
  $lease0 = Read-C3Lease
  if ($lease0.autoCredited -ne "0") { throw "Gems 新域自瞄份数非零：$($lease0.autoCredited)" }
  $null = Wait-C3 -Label "Gems 客户端初始零余额" -Check {
    param($ctx)
    $c = Read-C3AutoClient
    $ctx.last = "ui=$($c.uiDiamond) credited=$($c.diamondCredited) status=$($c.statusLabel)"
    if ($c.uiDiamond -eq "0" -and $c.diamondCredited -eq "0" -and $c.recovery -eq "ready") { return $c }
    return $null
  }
  Save-C3StepData "gems_fresh_domain" ([ordered]@{
    scope = $ScopeName; entry = $serverEntry; diamond = [int]$lease0.diamond
    credited = [int]$lease0.credited; owned = $false; autoCredited = [int]$lease0.autoCredited
  })

  $seq = Invoke-C3Async "diamond_sequence()" "diamond_sequence" 60
  if ($seq.pass -cne "true" -or $seq.seq -cne "0,100,0,100,0,0" -or $seq.seqOk -cne "true" -or
      $seq.sixth -cne "limit_reached_blocked" -or $seq.limit6Ok -cne "true" -or
      $seq.replay -cne "0,0,0,0" -or $seq.finalBal -ne "0") {
    throw "钻石累计/限购/花完重放序列失败：$($seq.raw)"
  }
  $aWrites = @(Get-C3WriteRows | Where-Object { $_.account -eq "A" })
  $cumAll = @($aWrites | Where-Object { $_.opType -eq "diamond_100_cumulative_credit" })
  $cumCommitted = @($cumAll | Where-Object { $_.status -eq "committed" })
  $cumBlocked = @($cumAll | Where-Object { $_.status -eq "aborted_by_mutator" -and $_.opId.EndsWith(":6..6") })
  $spendWrites = @($aWrites | Where-Object { $_.opType -eq "diamond_spend" })
  $autoWrites = @($aWrites | Where-Object { $_.opType -eq "auto_aim_permanent_unlock" })
  $expectedOps = @("1..1", "2..2", "3..3", "4..4", "5..5")
  $opsMatch = $cumCommitted.Count -eq 5
  if ($opsMatch) {
    for ($i = 0; $i -lt 5; $i++) {
      if (-not $cumCommitted[$i].opId.EndsWith(":" + $expectedOps[$i])) { $opsMatch = $false; break }
    }
  }
  if (-not $opsMatch -or $cumBlocked.Count -ne 2 -or $cumAll.Count -ne 7 -or
      $spendWrites.Count -ne 1 -or $spendWrites[0].status -cne "committed" -or $autoWrites.Count -ne 0) {
    throw "钻石写入流水结构异常：cumAll=$($cumAll.Count) committed=$($cumCommitted.Count) blocked6=$($cumBlocked.Count) spends=$($spendWrites.Count) autoWrites=$($autoWrites.Count)"
  }

  $dbEnd = Invoke-C3Async "read_back()" "read_back"
  Assert-C3ReadBack $dbEnd "0" "5" "false" "false" "Gems 序列后 DB"
  $cEnd = Wait-C3 -Label "Gems 客户端已达限购同步" -Check {
    param($ctx)
    $c = Read-C3AutoClient
    $ctx.last = "ui=$($c.uiDiamond) credited=$($c.diamondCredited)/$($c.diamondLimit) diamondStatus=$($c.diamondStatus) owned=$($c.owned)"
    if ($c.uiDiamond -eq "0" -and $c.diamondCredited -eq "5" -and $c.diamondStatus -eq "已达限购") { return $c }
    return $null
  }
  Save-C3StepData "gems_limit_and_replay" ([ordered]@{
    seq = $seq.seq; sixth = $seq.sixth; replay = $seq.replay; spend = $seq.spend
    committedCredits = $cumCommitted.Count; blockedSixth = $cumBlocked.Count
    diamond = [int]$dbEnd.diamond; credited = [int]$dbEnd.credited; autoOwned = $false
    diamondLabelText = $cEnd.diamondLabelText
  }) -Screenshot "c3_$($report.c3.scenario)_limit.png"
}

function Invoke-C3Samples {
  $scenarioName = [string]$report.c3.scenario
  if (-not $scenarioName) { $scenarioName = [string]$Scenario }
  if ($scenarioName -cnotin @("Aim", "AimBack", "Gems")) { throw "未知 C3 场景 Scenario=$scenarioName" }

  $flags = @{ serverAuto = $false; clientAuto = $false; serverContest = $false; clientContest = $false; clientWeapon = $false }
  $completed = $false
  try {
    $st = Get-EditorStatus
    if ($st.in_game_runtime -ne $true -or $st.editor_state -ne "playing" -or $st.play_session -ne $report.play_session) {
      throw "试玩会话与报告不一致：inGame=$($st.in_game_runtime) state=$($st.editor_state) session=$($st.play_session) report=$($report.play_session)"
    }
    if (-not $serverEntry -or -not $serverVoyage) { throw "首包入场或航次编号为空：$serverEntry / $serverVoyage" }

    # 已有旧版或残留探针先还原再注入，保证接口与钩子归属本局。
    Invoke-DuelCode server "local m=require('server.main') if m.autoAimProbe then m.autoAimProbe.stop() end return 'ok'" | Out-Null
    Invoke-DuelCode client "local m=require('client.main') if m.autoAimProbe then m.autoAimProbe.stop() end return 'ok'" | Out-Null

    $flags.clientWeapon = -not ((Invoke-DuelCode client "return tostring(require('client.main').weaponProbe ~= nil)") -eq "true")
    $flags.clientContest = -not ((Invoke-DuelCode client "return tostring(require('client.main').contestProbe ~= nil)") -eq "true")
    $flags.serverContest = -not ((Invoke-DuelCode server "return tostring(require('server.main').contestProbe ~= nil)") -eq "true")
    $flags.serverAuto = $true; $flags.clientAuto = $true

    $srvContestLine = Read-DuelProbe server m1_contest_probe
    $srvContestInit = Read-ProbeFields $srvContestLine "M1_CONTEST"
    $scopeName = [string]$srvContestInit.scope
    if ($scopeName -notmatch '^m1_contest_%w+$') { throw "非 m1_contest_ 隔离域：$scopeName" }
    Read-DuelProbe client m1_contest_probe | Out-Null
    $w0 = Read-ProbeFields (Read-DuelProbe client m1_weapon_probe) "M1_A3"
    if ($w0.entry -cne $serverEntry -or $w0.voyage -cne $serverVoyage) {
      throw "武器控件与首包船位不一致：entry=$($w0.entry)/$serverEntry voyage=$($w0.voyage)/$serverVoyage"
    }
    Read-DuelProbe server m1_auto_aim_probe | Out-Null
    Read-DuelProbe client m1_auto_aim_probe | Out-Null
    Invoke-C3AutoCall client "show()" | Out-Null
    # EUI 初次创建后坐标会随布局收敛，连续两次一致后再用于触摸点按。
    $null = Wait-C3 -Label "商店按钮坐标稳定" -Seconds 6 -Check {
      param($ctx)
      $p1 = Read-C3AutoPositions
      Start-Sleep -Milliseconds 200
      $p2 = Read-C3AutoPositions
      $ctx.last = "toggle1=$($p1.toggle_px) toggle2=$($p2.toggle_px)"
      if ($p1.toggle_px -ceq $p2.toggle_px -and $p1.reconcile_px -ceq $p2.reconcile_px -and $p1.toggle_px -match '^\d+,\d+$') { return $p2 }
      return $null
    }

    $scope = Read-ProbeFields (Invoke-C3AutoCall server "confirm_scope()") "M1_AUTO_AIM_SCOPE"
    if ($scope.ok -cne "true" -or $scope.scope -cne $scopeName -or $scope.entry -cne $serverEntry) {
      throw "隔离域回执不一致：scope=$($scope.scope) expected=$scopeName entry=$($scope.entry)/$serverEntry"
    }
    $route = Read-ProbeFields (Invoke-C3AutoCall server "ledger_route_info()") "M1_AUTO_AIM_ROUTE"
    if ($route.autoHandler -cne "true" -or $route.diamondHandler -cne "true" -or $route.sameStore -cne "true") {
      throw "两件样品账本通路不一致：$($route | ConvertTo-Json -Compress)"
    }
    $cat = Read-ProbeFields (Invoke-C3AutoCall server "catalog_status()") "M1_AUTO_AIM_CATALOG"
    $autoParts = ([string]$cat.auto).Split("|")
    $diamondParts = ([string]$cat.diamond).Split("|")

    $report.c3["scope"] = $scopeName
    $report.c3["pendingPlatform"] = @(
      "两件样品均以 isSimulated=true 的隔离 platformQuery 走正式 entitlementLedger:reconcile_business_item 入账，未走真实平台扣费与 CommodityService.HasCommodity/GetCommodityCount 查询。"
      "GoodsPurchaseCompleted 与 CommodityObtain 平台回调的真实触发、携入（isBringInto）与先于加载到达时的挂起补账未在平台触发。"
      "diamond_100 正式编号绑定后需核实 ConsumptionMode.AMOUNT 的 CommodityNum 实际扣减、平台侧永久限购 5 次与 purchaseLimitType 跨局累计口径（当前 catalog 绑定 raw=$($diamondParts[0]) commodity=$($diamondParts[2])）。"
      "auto_aim 正式编号绑定后需核实永久限购 1 次的平台侧重复购买拦截、消费方式与跨局携入（当前 catalog 绑定 raw=$($autoParts[0]) commodity=$($autoParts[2])）。"
    )
    Save-C3StepData "preflight" ([ordered]@{
      scenario = $scenarioName; scope = $scopeName; session = $report.play_session
      entry = $serverEntry; voyage = $serverVoyage; account = $scope.account
      catalogEnv = $cat.env; autoCatalog = $cat.auto; diamondCatalog = $cat.diamond
    })

    $null = Wait-C3 -Label "乙机器人建船与泊位" -Seconds 25 -Check {
      param($ctx)
      $b = Read-C3ContestServer "B"
      $ctx.last = "hull=$($b.hull) hp=$($b.hp) entry=$($b.entry)"
      if ($b.hull -eq "true" -and $b.hp -and $b.entry) { return $b }
      return $null
    }

    switch ($scenarioName) {
      "Aim" { $null = Invoke-C3ScenarioAim $scopeName }
      "AimBack" { $null = Invoke-C3ScenarioAimBack $scopeName }
      "Gems" { $null = Invoke-C3ScenarioGems $scopeName }
    }
    $completed = $true
  } finally {
    Invoke-C3CleanupStep $flags $completed
    try { Save-Report } catch { }
  }
  if (-not $completed) { throw "C3 $scenarioName 未完成" }
  $report.c3["passed"] = $true
  Save-Report
}
