# 由 m0_smoke.ps1 -Duel 调用，沿用同一实例、试玩会话、截图校验和检查点。
function Invoke-DuelCode([string]$Platform, [string]$Source) {
  $res = Invoke-CliJson @("exec", "--platform", $Platform, $Source, "--exec-timeout", "55")
  if (-not $res.Data.success -or $res.Data.execution_mode -ne "sync_eval" -or $res.Data.result_truncated) {
    throw "$Platform 执行失败 $($res.Raw)"
  }
  return ([string]$res.Data.result).Trim()
}

function Read-DuelProbe([string]$Platform, [string]$Name) {
  $res = Invoke-Probe $Platform (Join-Path $scriptDir "$Name.lua")
  if (-not $res.ok) { throw "$Name 失败 $($res.text)" }
  return $res.text.Trim()
}

function Save-DuelShot([string]$Name) {
  $report.phase = "duel_$Name"
  $shot = Capture-ValidShot "$Name.png"
  $report.duel.screenshots[$Name] = $shot
  Save-Report
  if (-not $shot.valid) { throw "$Name 截图无效" }
}

function Read-Gestures {
  $line = Invoke-DuelCode client "return require('client.main').weaponProbe.read()"
  $data = Read-ProbeFields $line "M1_A3"
  if ($data.entry -cne $serverEntry -or $data.voyage -cne $serverVoyage) { throw "武器控件已经换船" }
  return $data
}

function Read-DuelBot([string]$Method = "read()") {
  $line = Invoke-DuelCode server "return require('server.main').duelProbe.$Method"
  $bot = Read-ProbeFields $line "M1_DUEL"
  if ($bot.run -cne $report.duel.serverRun -or ($bot.ok -ne "true" -and $bot.stopped -ne "true")) {
    throw "机器人异常 $line"
  }
  return $bot
}

function Confirm-DuelView([int]$BotHp) {
  $frame = Invoke-DuelCode client "return require('client.main').weaponProbe.duel_view()"
  $view = Read-ProbeFields $frame "M1_VIEW"
  if ($view.bot -cne $report.duel.botVoyage -or $view.self -ne "true" -or
      $view.hull -ne "true" -or $view.bar -ne "true" -or $view.model -ne "true" -or
      $view.hp -cne "$BotHp/500") { throw "目标及血条未同屏或显示生命不符 $frame" }
  return $view
}

function Send-WeaponTouch([string]$Weapon, [string]$Phase = "tap", [string]$Point) {
  if (-not $Point) { $Point = $buttons["$($Weapon)_px"] }
  $x, $y = $Point.Split(",")
  $res = Invoke-CliJson @("input", "touch", $x, $y, "--phase", $Phase)
  if (-not $res.Data.success) { throw "$Weapon $Phase 失败 $($res.Raw)" }
}

function Wait-Duel([scriptblock]$Check, [string]$Reason, [int]$Seconds = 12) {
  $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
  do {
    $sample = & $Check
    if ($sample) { return $sample }
    Start-Sleep -Milliseconds 200
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "双船交火超时 $Reason"
}

function Read-DuelShips {
  $status = Invoke-DuelCode server @'
local m = require('server.main')
local r = m.runtime
local rows = { 'M1_SHIPS', 'run=' .. r.banner.runId, 'occupied=' .. r.registry.occupiedCapacity,
  'bodies=' .. #m.shipBody:list_ship_poses(), 'flying=' .. tostring(next(r.areaState.shotsBySalvo) ~= nil) }
for _, s in pairs(r.registry.sessionsByAccount) do
  local who = s.actorKind == 'player' and 'player' or 'bot'
  rows[#rows+1] = who .. '=' .. tostring(s.voyageId)
  if s.combat then rows[#rows+1] = who .. 'Hp=' .. tostring(s.combat.hp) end
  if s.voyageId then
    rows[#rows+1] = who .. 'X=' .. s.shipPosition.x
    rows[#rows+1] = who .. 'Z=' .. s.shipPosition.z
    rows[#rows+1] = who .. 'Heading=' .. s.shipHeadingDeg
  end
end
return table.concat(rows,' ')
'@
  $ships = Read-ProbeFields $status "M1_SHIPS"
  if ($ships.player -cne $serverVoyage -or $ships.run -cne $report.duel.serverRun) { throw "服务端已换局或换船" }
  return $ships
}

function Test-DuelShipHp([string]$Frame, [string]$Voyage, [int]$Hp) {
  $id = [regex]::Escape($Voyage)
  return $Frame -cmatch "(?m)^ship=$id hp=$Hp(?:\.0+)?\r?$"
}

function Test-DuelHit([string]$Frame, [string]$Voyage, [int]$Index, [int]$Hp, [string]$Radius) {
  $id = [regex]::Escape($Voyage)
  $hit = "(?m)^salvo=\S+ index=$Index target=$id hp=$Hp(?:\.0+)? "
  if ($Radius) { $hit += "radius=$([regex]::Escape($Radius)) " }
  return $Frame -cmatch $hit
}

function Save-DuelResult([string]$Name, [int]$PlayerHp, [int]$BotHp) {
  $sample = Wait-Duel {
    $ships = Read-DuelShips
    $client = Invoke-DuelCode client "return require('client.main').combatProbe.read()"
    $botOk = if ($BotHp -eq 0) {
      -not $ships.bot -and $ships.occupied -eq "1" -and $ships.bodies -eq "1" -and
        -not $client.Contains("ship=$($report.duel.botVoyage) ")
    } else {
      $ships.bot -ceq $report.duel.botVoyage -and [double]$ships.botHp -eq $BotHp -and
        (Test-DuelShipHp $client $ships.bot $BotHp)
    }
    $report.duel.last = [ordered]@{ server = $ships; client = $client }
    if ($ships.flying -eq "false" -and [double]$ships.playerHp -eq $PlayerHp -and
        (Test-DuelShipHp $client $serverVoyage $PlayerHp) -and $botOk) { return $report.duel.last }
    Save-Report
  } "$Name 预期玩家 $PlayerHp、机器人 $BotHp"
  $report.duel.Remove("last")
  $report.duel.samples[$Name] = $sample
  Save-Report
  return $sample.client
}

function Confirm-DuelHeading {
  $pose = Read-ShipPose server
  # 位置纠偏的最后一次按键可能是南行。用最短操船输入朝北，再回读实际船头。
  $headingToleranceDegrees = 0.2
  if ([Math]::Abs(([double]$pose.heading + 180) % 360 - 180) -gt $headingToleranceDegrees) {
    Send-ShipInput D 40
    $pose = Read-ShipPose server
  }
  if ($pose.moving -ne "false" -or [Math]::Abs(([double]$pose.heading + 180) % 360 - 180) -gt $headingToleranceDegrees) {
    throw "试射点未朝北停稳，实际航向 $($pose.heading)"
  }
  return $pose
}

function Test-DuelInputs {
  $report.duel.scene = Read-DuelProbe server m1_scene_probe
  $scene = Read-ProbeFields $report.duel.scene "M1_SCENE"
  if ($scene.ok -ne "true" -or $scene.shot1 -ne "clear" -or $scene.shot2 -ne "clear" -or
      $scene.shot3 -notmatch "树干" -or $scene.crowns -ne "8" -or $scene.gates -ne "4") {
    throw "三处试射点、树干、穿冠或港门不符"
  }
  $report.duel.serverRun = $scene.run
  $start = Read-ShipPose server
  if ($start.berth -ne "true") { throw "需要从东港新航次启动" }
  $report.duel.berth = $start
  $report.duel.hud = $buttons
  if ($buttons.hud -ne "true" -or $buttons.inHarbor -ne "true" -or $buttons.bars -ne "0" -or
      $buttons.slots -cne "2-,1*,3-,4-,5-" -or
      [double]$buttons.hp -ne 500 -or [double]$buttons.maxHp -ne 500) {
    throw "需要满血且只有默认霰弹的新船，实测弹位 $($buttons.slots)"
  }
  Send-WeaponTouch solid
  $report.duel.locked = Wait-Duel {
    $sample = Read-Gestures
    if ($sample.lastReason -eq "ammo_locked" -and $sample.slots -ceq $buttons.slots -and
        $sample.shipActions -eq $buttons.shipActions) { return $sample }
  } "未购实心弹仍发出请求或缺少锁定反馈"
  Send-WeaponTouch cannon
  $report.duel.harbor = Wait-Duel {
    $result = Invoke-DuelCode client "return require('client.main').combatProbe.read()"
    if ($result.Contains("weapon=cannon accepted=false reason=in_harbor")) { return $result }
  } "港内拒绝"
  Save-DuelShot harbor
  Start-DuelBot

  foreach ($point in $start.approach.Split("|")[0..5]) {
    $x, $z = $point.Split(",")
    Move-ShipAxis x $x
    Move-ShipAxis z $z
  }
  $report.duel.outside = Confirm-DuelHeading
  $before = Wait-Duel {
    $sample = Read-Gestures
    if ($sample.inHarbor -eq "false") { return $sample }
  } "实船出港后 HUD 仍在港内"
  $report.duel.outsideHud = $before
  Send-WeaponTouch torpedo began
  try {
    Save-DuelShot held
  } finally {
    Send-WeaponTouch torpedo ended $buttons.cancel_px
  }
  $after = Read-Gestures
  $report.duel.cancel = $after
  if ([int]$after.cancelEnds -ne ([int]$before.cancelEnds + 1) -or $before.intents -ne $after.intents -or
      $after.active -ne "none") { throw "取消区松手仍提交了请求或手势未结束" }

  $from = $buttons.cannon_ui
  $cx, $cy = $from.Split(",")
  $move = ([double]$buttons.cancel_ui.Split(",")[1] - [double]$cy) * 0.45
  $to = [string]::Format([cultureinfo]::InvariantCulture, "{0:F2},{1:F2}", ([double]$cx - $move), ([double]$cy + $move / 3))
  $gui = "game:GetService('Players').LocalPlayer.PlayerGui.ScreenGui"
  Invoke-DuelCode client "$($gui):SimulateSwipe(Vector2.New($from),Vector2.New($to),5) return 'started'" | Out-Null
  $report.duel.aim = Wait-Duel {
    $sample = Read-Gestures
    if ($sample.aimMode -eq "drag" -and $sample.preview -eq "left" -and [int]$sample.leftFrames -gt 0) {
      return $sample
    }
  } "出港后左舷落点预览缺失"
  Send-ShipInput A 350
  Save-DuelShot aiming
  $drag = Wait-Duel {
    $sample = Read-Gestures
    if ($sample.active -eq "none" -and $sample.lastMode -eq "drag") { return $sample }
  } "边航行边瞄准"
  $report.duel.drag = $drag
  if ([double]$drag.meters -lt 1 -or [int]$drag.intents -ne ([int]$after.intents + 1)) {
    throw "拖动期间未航行或松手提交次数异常"
  }
  if ([int]$drag.rightFrames -lt 1 -or [int]$drag.leftFrames -lt 1) {
    throw "同一次拖瞄转向前后的左右舷标记或落点坐标异常"
  }
  Send-WeaponTouch torpedo
  Save-DuelShot gate
  $report.duel.gate = Wait-Duel {
    $result = Invoke-DuelCode client "return require('client.main').combatProbe.read()"
    $op = [regex]::Match($result, 'weapon=torpedo accepted=true reason=nil salvo=(\S+)')
    if ($op.Success) {
      $id = [regex]::Escape($op.Groups[1].Value)
      $hit = [regex]::Match($result, "salvo=$id index=1 target=nil hp=nil radius=0(?:\.0+)? x=(\S+) z=(\S+)")
      if ($hit.Success) {
        $x = [double]$hit.Groups[1].Value
        $z = [double]$hit.Groups[2].Value
        $check = Invoke-DuelCode server @"
local gate = require('common.domain.scene_config').get_scene().harbor.gates[1]
local p,q = gate.a,gate.b
return tostring(math.abs(($x-p.x)*(q.z-p.z)-($z-p.z)*(q.x-p.x))<0.01 and $x>=p.x and $x<=q.x)
"@
        if ($check -ne "true") { throw "鱼雷终止点未落在西北港门" }
        return $result
      }
    }
  } "鱼雷门线终止"
  Move-ShipAxis z ([double]$report.duel.outside.z)
  $report.duel.returned = Confirm-DuelHeading
  Save-Report
}

function Start-DuelBot {
  $report.phase = "duel_spawn"
  $report.duel.botStart = Read-DuelProbe server m1_duel_probe
  $berths = Wait-Duel {
    $ships = Read-DuelShips
    if ($ships.occupied -eq "2" -and $ships.bodies -eq "2" -and $ships.bot -and $ships.bot -ne "nil") {
      return $ships
    }
  } "第二泊位建船" 30
  $report.duel.ships = $berths
  $report.duel.botVoyage = $berths.bot
  if ($berths.bot -eq $serverVoyage) { throw "机器人和玩家共享航次" }
  if ([double]$berths.playerX -ne 181.5 -or [double]$berths.botX -ne 193.5 -or
      [double]$berths.playerZ -ne 0 -or [double]$berths.botZ -ne 0) { throw "双船未在东港分泊" }
  Save-DuelResult berth 500 500 | Out-Null
}

function Test-Crossfire {
  $berths = $report.duel.ships
  $report.duel.originalYaw = Invoke-DuelCode client "return require('client.main').weaponProbe.face_north()"
  $report.duel.sail = Read-DuelBot "sail()"
  $report.phase = "duel_sail"
  Save-Report
  $report.duel.arrival = Wait-Duel {
    $bot = Read-DuelBot
    if ($bot.duelReady -eq "true" -and $bot.moving -eq "false" -and $bot.voyage -ceq $berths.bot) { return $bot }
    $report.duel.last = $bot
    Save-Report
  } "机器人未到达试射点" 40
  Save-DuelResult ready 500 500 | Out-Null
  $report.duel.ready = Wait-Duel {
    $sample = Read-Gestures
    if ($sample.bars -eq "1" -and $sample.preview -eq "none") { return $sample }
  } "附近战舰血条或瞄准预览未对齐"
  $report.duel.readyView = Confirm-DuelView 500
  Save-DuelShot ready

  Send-WeaponTouch cannon
  Save-DuelShot salvo
  Send-WeaponTouch cannon
  $report.duel.reload = Wait-Duel {
    $sample = Read-Gestures
    if ($sample.lastReason -eq "cooldown" -and $sample.toast -ceq "火炮装填未就绪" -and
        [double]$sample.cannonCd -gt 0) { return $sample }
  } "火炮装填或冷却提示缺失"
  Save-DuelShot reload
  $cannon = Save-DuelResult cannon 500 420
  if (-not (Test-DuelHit $cannon $berths.bot 1 460) -or -not (Test-DuelHit $cannon $berths.bot 2 420) -or
      $cannon -notmatch "weapon=cannon accepted=false reason=cooldown") { throw "霰弹逐发命中或冷却回执异常" }
  $report.duel.reloadView = Confirm-DuelView 420

  $report.duel.fire = Read-DuelBot "fire('cannon')"
  Save-DuelShot incoming
  $first = Wait-Duel {
    $state = Read-DuelBot
    if ($state.lastAccepted -eq "true" -and $state.lastShots -eq "3") { return $state }
  } "未收到还击齐射回执"
  $report.duel.accepted = $first
  $report.duel.replay = Read-DuelBot "replay()"
  if ($report.duel.replay.lastOp -cne $first.lastOp -or $report.duel.replay.lastSalvo -cne $first.lastSalvo) {
    throw "同编号还击产生了新齐射"
  }
  $counter = Save-DuelResult counter 420 420
  if (-not (Test-DuelHit $counter $serverVoyage 1 460) -or
      -not (Test-DuelHit $counter $serverVoyage 2 420)) { throw "机器人还击结果异常" }

  Send-WeaponTouch torpedo
  Save-DuelShot torpedo
  $torpedo = Save-DuelResult torpedo 420 320
  if (-not (Test-DuelHit $torpedo $berths.bot 1 320 '2.5')) { throw "鱼雷命中或半径异常" }
  $report.duel.inputs = Read-Gestures
  $report.duel.damageView = Confirm-DuelView 320
  $view = $report.duel.damageView
  if ($view.cannon -ne "3" -or $view.counter -ne "3" -or $view.torpedo -ne "1" -or
      [double]$view.maxError -gt 0.002) {
    throw "交火弹体未同屏或网格偏离弹道 $($view | ConvertTo-Json -Compress)"
  }
  if ($view.texts -ne "5" -or $view.splitDamage -ne "true" -or $view.torpedoDamage -ne "true") {
    throw "伤害飘字数量不符、霰弹数字重叠或鱼雷伤害缺失 $($view | ConvertTo-Json -Compress)"
  }
  if ([double]$report.duel.inputs.hp -ne 420 -or [double]$report.duel.inputs.torpedoCd -le 0 -or
      [int]$report.duel.inputs.launched -lt ([int]$report.duel.ready.launched + 7)) {
    throw "HUD 未显示实扣生命、鱼雷装填或双方七发弹体"
  }
  Save-DuelShot damage
  Send-WeaponTouch sprint
  $report.duel.sprint = Wait-Duel {
    $sample = Read-Gestures
    if ($sample.sprintActive -eq "true" -and [double]$sample.sprintCd -gt 25 -and
        [double]$sample.sprintCd -le 30) { return $sample }
  } "冲刺未进入五秒加速与三十秒冷却"
  Save-DuelShot sprint
  $report.duel.late = Invoke-DuelCode client "return require('client.main').weaponProbe.late_salvo()"
  if ($report.duel.late -cne "M1_LATE progress=0.4 indices=2,3 muzzle=0 floats=0 stale=0") {
    throw "迟到齐射或旧回执的补现结果异常 $($report.duel.late)"
  }
  Save-DuelShot late
}

function Invoke-Duel {
  $report.duel = [ordered]@{ samples = [ordered]@{}; screenshots = [ordered]@{}; passed = $false }
  $report.phase = "duel_start"
  Save-Report
  try {
    $buttons = Read-ProbeFields (Read-DuelProbe client m1_weapon_probe) "M1_A3"
    $report.duel.clientRun = $buttons.run
    $report.duel.initial = Read-DuelProbe client m1_combat_probe
    if (-not $report.duel.initial.Contains("run=$($buttons.run) ")) { throw "客户端运行编号不一致" }
    Test-DuelInputs
    Test-Crossfire
  } finally {
    $current = Get-EditorStatus
    if ($current.in_game_runtime -and $current.play_session -ceq $report.play_session) {
      try {
        $report.duel.stop = Invoke-DuelCode server "local p=require('server.main').duelProbe return p and p.stop()"
        if ($report.duel.botVoyage) {
          $report.duel.released = Wait-Duel {
            $bot = Read-DuelBot
            if ($bot.stopped -eq "true" -and $bot.cleaned -eq "true") { return $bot }
          } "机器人离场、租约或控制器未清理"
          if ($report.duel.samples.torpedo) {
            $cleanup = Save-DuelResult cleanup 420 0
            if (-not $cleanup.Contains("action=sprint accepted=true")) { throw "缺少冲刺受理回执" }
            $report.duel.cleared = Wait-Duel {
              $sample = Read-Gestures
              if ($sample.bars -eq "0" -and $sample.bullets -eq "0" -and $sample.floats -eq "0" -and
                  $sample.effects -eq "0" -and $sample.launched -eq $sample.removed) { return $sample }
            } "战场还残留血条、飘字、特效或弹体"
            Save-DuelShot cleanup
          }
        }
      } finally {
        Invoke-DuelCode client @'
local main = require('client.main')
if main.combatProbe then main.combatProbe.stop() end
if main.weaponProbe then main.weaponProbe.stop() end
return 'stopped'
'@ | Out-Null
      }
    }
    Save-Report
  }
  if (-not $report.duel.samples.cleanup) { throw "缺少机器人回收回执" }
  $report.duel.passed = $true
  Save-Report
}
