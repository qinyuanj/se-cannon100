function Wait-C3Counter([string]$Side, [string]$Call, [string]$Prefix) {
  return Wait-Duel {
    $line = Invoke-DuelCode $Side "return require('$Side.main').contestProbe.counter.$Call"
    if ($line -ne "waiting") { return Read-ProbeFields $line $Prefix }
  } "$Side $Call" 25
}

function ConvertTo-C3LuaLiteral($Value) {
  if ($null -eq $Value) { return "nil" }
  if ($Value -is [bool]) {
    if ($Value) { return "true" } else { return "false" }
  }
  if ($Value -is [int] -or $Value -is [long]) {
    return $Value.ToString([Globalization.CultureInfo]::InvariantCulture)
  }
  if ($Value -is [double]) {
    return $Value.ToString("R", [Globalization.CultureInfo]::InvariantCulture)
  }
  if ($Value -is [System.Collections.IDictionary]) {
    $parts = foreach ($key in $Value.Keys) {
      if ($key -notmatch '^[a-zA-Z_][a-zA-Z0-9_]*$') { throw "非法 Lua 字段名 $key" }
      $key + "=" + (ConvertTo-C3LuaLiteral $Value[$key])
    }
    return "{" + ($parts -join ", ") + "}"
  }
  $text = [string]$Value
  if ($text -match '[\x00-\x1f\x7f]') { throw "Lua 参数含控制字符" }
  return '"' + $text.Replace('\', '\\').Replace('"', '\"') + '"'
}

function ConvertFrom-C3Double([string]$Value) {
  $number = 0.0
  if (-not [double]::TryParse($Value, [Globalization.NumberStyles]::Float,
      [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -or
      [double]::IsNaN($number) -or [double]::IsInfinity($number)) {
    throw "无效的真实包数值 $Value"
  }
  return $number
}

function Invoke-C3SaveBeforeLeave {
  $last = $report.contest.steps[-1].A
  $a = Wait-Contest A @{
    entry = $last.entry; voyage = $last.voyage; level = 2; skills = "10,19"; balance = 320
    ammo = 2; streak = 2; bounty = 105; hull = "true"
  }
  $b = Wait-Contest B @{ balance = 50; hp = 500; level = 1; hull = "true"; history = 2 }
  foreach ($side in "client", "server") { Read-DuelProbe $side m1_counter_probe | Out-Null }
  $watch = Wait-C3Counter client "watch('$($last.voyage)')" M1_WATCH
  if ($watch.own -ne "true" -or $watch.bar -ne "not_applicable" -or $watch.voyage -cne $last.voyage) {
    throw "离场前 PC 甲未绑定第七步航次 $($watch | ConvertTo-Json -Compress)"
  }
  Save-C3Step "before_leave" @{ watch = $watch; A = $a; B = $b }
  $inputPacket = Wait-C3Counter client "record_input()" M1_INPUT
  $recorded = Wait-C3Counter server "record_old()" M1_OLD
  if ($inputPacket.entry -cne $last.entry -or $inputPacket.voyage -cne $last.voyage -or
      [int64]$inputPacket.seq -gt [int64]$recorded.controlSeq -or $inputPacket.epoch -cne $recorded.lastEpoch -or
      $recorded.entry -cne $last.entry -or $recorded.voyage -cne $last.voyage -or
      $recorded.weaponEntry -cne $last.entry -or $recorded.weaponVoyage -cne $last.voyage -or
      $recorded.controlSeq -notmatch '^\d+$' -or [int64]$recorded.controlSeq -lt 1 -or
      $a.operations.Split(",") -cnotcontains $recorded.op) {
    throw "第七步旧信息或真实包记录不符 $($recorded | ConvertTo-Json -Compress)"
  }
  $profiles = Read-ContestGrowth
  Save-C3Step "saved" @{ inputPacket = $inputPacket; old = $recorded; A = $a; B = $b; profiles = $profiles }
}

function Invoke-C3Rejoin {
  if ($Ending -ne "After" -or $PlayerSide -ne "B") { throw "同局离场重进对照仅用于 After 的机器人甲" }
  $old = $report.contest.steps[-1].A
  $other = Wait-Contest B @{ balance = 50; hp = 500; hull = "true" }
  foreach ($side in "client", "server") { Read-DuelProbe $side m1_counter_probe | Out-Null }
  $watch = Wait-C3Counter client "watch('$($old.voyage)')" M1_WATCH
  if ($watch.bar -ne "true" -or $watch.own -ne "false" -or $watch.voyage -cne $old.voyage) {
    throw "离场前 PC 乙未见机器人甲血条或航次不符"
  }
  Save-C3Step "watch" @{ old = $watch; B = $other }
  $counter = "require('server.main').contestProbe.counter"
  Invoke-DuelCode server "return $counter.leave_bot()" | Out-Null
  $released = Wait-C3Counter server "released()" M1_RELEASE
  if ($released.entry -cne $old.entry -or $released.voyage -cne $old.voyage) { throw "离场的船与机器人甲不符" }
  $null = Wait-C3Counter client "cleared()" M1_CLEARED
  Save-C3Step "release" $released
  Invoke-DuelCode server "return $counter.join_bot()" | Out-Null
  $fresh = Wait-C3Counter server "restored()" M1_RESTORED
  $report.contest.botEntry = $fresh.entry
  $cleared = Wait-C3Counter client "cleared()" M1_CLEARED
  $stale = Wait-C3Counter server "replay_bot()" M1_STALE
  if ($stale.reason -cne "stale_entry" -or $stale.controlReason -cne "stale_entry" -or
      $stale.authReason -cne "stale_entry" -or $stale.action -cne "reject" -or
      $stale.moving -ne "false" -or $stale.unchanged -ne "true" -or $stale.noReceipt -ne "true" -or
      $stale.controlSeq -notmatch '^\d+$' -or [int64]$stale.controlSeq -lt 1 -or
      $old.operations.Split(",") -cnotcontains $stale.op) {
    throw "旧操控包或旧武器操作未失效 $($stale | ConvertTo-Json -Compress)"
  }
  $a = Wait-Contest A @{
    entry = $fresh.entry; voyage = $fresh.voyage; level = 2; skills = "10,19"; balance = 320
    hp = 600; maxHp = 600; ammo = 2; xp = 0; goal = 150; streak = 0; bounty = 70; reload = 5; hull = "true"
  }
  $b = Wait-Contest B @{ entry = $other.entry; voyage = $other.voyage; balance = 50; hp = 500; hull = "true" }
  $pc = Wait-Contest PC @{
    entry = $b.entry; voyage = $b.voyage; hp = [int]$b.hp; wallet = $b.balance
    chosen = $b.skills; bounty = $b.bounty; streak = $b.streak; controllable = "true"
  }
  $profiles = Read-ContestGrowth
  Save-C3Step "rejoin" @{
    A = $a; B = $b; PC = $pc; old = $cleared; replay = $stale; profiles = $profiles
  }
}

function Send-C3Volley([string]$Weapon) {
  Wait-Duel {
    $actor = Read-Contest B
    if ($actor[$Weapon] -eq "nil" -or [double]$actor.time -ge [double]$actor[$Weapon]) { return $actor }
  } "等待乙的 $Weapon 装填" | Out-Null
  if ($PlayerSide -eq "B") {
    Send-WeaponTouch $Weapon
  } else {
    $id = Invoke-DuelCode server "return require('server.main').contestProbe.fire('$Weapon')"
    if ($id -notmatch ":salvo:") { throw "乙发射 $Weapon 失败 $id" }
  }
}

function Invoke-C3Counter {
  $bounty = if ($Ending -eq "Before") { 105 } else { 70 }
  $balance = 50 + $bounty
  $victim = Wait-Contest A @{ bounty = $bounty; level = 2; balance = 320; hull = "true" }
  $killer = Wait-Contest B @{ hp = 500; level = 1; xp = 0; balance = 50 }
  Save-C3Step "counter_start" @{ A = $victim; B = $killer }
  $health = if ($Ending -eq "Before") { @(300, 180, 0) } else { @(380, 260, 40, 0) }
  for ($round = 1; $round -le $health.Count; $round++) {
    Send-C3Volley cannon
    if ($round -in 1, 3) { Send-C3Volley torpedo }
    $hit = Wait-Contest A @{ hp = $health[$round - 1] }
    $shots = Invoke-DuelCode server "return require('server.main').contestProbe.story.shots()"
    Save-C3Step "counter_$round" @{ A = $hit; shots = $shots }
  }
  $dead = Wait-Contest A @{ hp = 0; hull = "false"; frozen = $bounty; outCount = 1 }
  $won = Wait-Contest B @{ balance = $balance; level = 1; xp = 75; inCount = 1; voyage = $killer.voyage }
  $sunk = Read-ProbeFields (Invoke-DuelCode server "return require('server.main').contestProbe.story.read()") M1_STORY
  if ($won.incoming -cne "$($dead.death)/credited/$bounty/300" -or
      [math]::Abs([double]$dead.reviveAt - [double]$sunk.sunkAt - 20) -gt 0.001) {
    throw "反杀编号、75 经验、赏格或 20 秒倒计时不符 $($won.incoming) $($dead.reviveAt) $($sunk.sunkAt)"
  }
  $expected = if ($PlayerSide -eq "A") { @{ hp = 0; death = $dead.death } } else { @{ wallet = $balance; progress = 75 } }
  $pc = Wait-Contest PC $expected
  Save-C3Step "frozen" @{ A = $dead; B = $won; PC = $pc; at = $sunk.sunkAt }
  $revival = Skip-C3RevivalWait $dead.death
  if ([math]::Abs([double]$revival.deadline - [double]$dead.reviveAt) -gt 0.01) {
    throw "反杀冻结与快进起点不一致"
  }
  $alive = Wait-Contest A @{
    entry = $victim.entry; hp = 500; maxHp = 500; level = 1; xp = 0; goal = 100; skills = "10"
    balance = 320; ammo = 2; reload = 6; history = 1; lastDeath = $dead.death; removed = 19; death = "nil"
    hull = "true"; route = "normal"; shieldDuration = 5
  } 30
  $profiles = Read-ContestSettlement
  if ($alive.voyage -eq $victim.voyage -or [double]$alive.spawned -lt [double]$dead.reviveAt -or
      $profiles.A.lastDeath -cne $dead.death -or $profiles.A.removed -ne "19" -or $profiles.A.skills -ne "10" -or
      $profiles.A.level -ne "1" -or $profiles.A.history -ne "1" -or $profiles.B.incoming -cne $won.incoming -or
      $profiles.A.outgoing -cne "$($dead.death)/confirmed/$bounty/300" -or $profiles.B.growthXpQuarters -ne "300" -or
      $profiles.B.balance -ne "$balance" -or [double]$profiles.B.xp -ne 75) {
    throw "甲复活或乙反杀的持久账不符 $($profiles | ConvertTo-Json -Compress)"
  }
  if ($PlayerSide -eq "A") {
    $pc = Wait-Contest PC @{ voyage = $alive.voyage; hp = 500; wallet = 320; chosen = "10"; reload = 6 }
  }
  $writes = Invoke-DuelCode server "return require('server.main').contestProbe.writes()"
  Save-C3Step "revived" @{ revival = $revival; A = $alive; B = $won; PC = $pc; profiles = $profiles; writes = $writes }
}

function Invoke-C3Ending {
  $report.contest.ending = $Ending
  $bSide = if ($PlayerSide -eq "A") { "server" } else { "client" }
  Move-Contest 'return' $bSide
  if ($Ending -eq "Rejoin") { Invoke-C3SaveBeforeLeave }
  if ($Ending -eq "After") { Invoke-C3Rejoin }
  if ($Ending -eq "After") {
    Move-Contest redeploy server
    Move-Contest close client
  }
  if ($Ending -ne "Rejoin") { Invoke-C3Counter }
  $report.c3.passed = $true
}

function Confirm-C3Handoff {
  if (-not $PreviousSummary -or -not (Test-Path -LiteralPath $PreviousSummary -PathType Leaf)) {
    throw "Handoff 需要 -PreviousSummary 指向 Rejoin 的 summary.json"
  }
  $before = Get-Content -LiteralPath $PreviousSummary -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
  $savedStep = @($before.c3.steps | Where-Object { $_.name -eq "saved" })[0]
  if (-not $savedStep -or $before.editor_state -ne "idle" -or $before.exitCheck.passed -ne $true -or
      $before.exitCheck.dirty -eq $true) {
    throw "Rejoin 前场未完成真实 stop --wait-idle 落盘或缺少 saved 回执"
  }
  if ($report.play_session -ceq $before.play_session -or
      $report.runtime.server.run -ceq $before.runtime.server.run -or
      $report.runtime.client.run -ceq $before.runtime.client.run -or
      $report.runtime.server.scope -cne $before.contest.initial.scope) {
    throw "Handoff 必须是同隔离域的全新会话与双端运行号"
  }
  $savedOld = $savedStep.data.old
  $inputPacket = $savedStep.data.inputPacket
  $report.contest = [ordered]@{
    steps = @(); passed = $false; playerSide = "A"; botSide = "B"
    initial = @{ run = $report.runtime.server.run; scope = $report.runtime.server.scope }
  }
  $buttons = Read-ProbeFields (Read-DuelProbe client m1_weapon_probe) M1_A3
  try {
    foreach ($side in "server", "client") {
      Read-DuelProbe $side m1_contest_probe | Out-Null
      Invoke-DuelCode $side "require('$side.main').contestProbe.set_player_side('A') return 'bound'" | Out-Null
    }
    $a = Wait-Contest A @{
      balance = 320; level = 2; xp = 0; progress = 0; goal = 150; skills = "10,19"; chosen = "10,19"
      ammo = 2; streak = 0; bounty = 70; hp = 600; maxHp = 600; hull = "true"; history = 0; death = "nil"
    } 25
    if ($a.owned.Split(",") -notcontains "2" -or $a.entry -ceq $savedOld.entry -or $a.voyage -ceq $savedOld.voyage) {
      throw "Handoff PC 甲未分配新入场/新航次或装备未恢复"
    }
    $report.contest.botEntry = (Read-Contest B).entry
    $b = Wait-Contest B @{ balance = 50; history = 2; hp = 500; level = 1; hull = "true" } 25
    $pc = Wait-Contest PC @{
      entry = $a.entry; voyage = $a.voyage; chosen = "10,19"; wallet = 320; goal = 150; progress = 0
      hp = 600; maxHp = 600; ammo = 2; streak = 0; bounty = 70; controllable = "true"; ownVisual = "true"
    } 25
    foreach ($side in "client", "server") { Read-DuelProbe $side m1_counter_probe | Out-Null }
    $oldVoyageLua = ConvertTo-C3LuaLiteral $savedOld.voyage
    $oldEntryLua = ConvertTo-C3LuaLiteral $savedOld.entry
    $cleared = Wait-C3Counter client "cleared($oldVoyageLua)" M1_CLEARED
    $serverClean = Wait-C3Counter server "server_clean($oldVoyageLua, $oldEntryLua)" M1_SERVER_CLEAN
    if ($cleared.old -cne $savedOld.voyage -or $cleared.bound -cne $a.voyage -or
        $cleared.oldHull -ne "false" -or $cleared.oldBar -ne "false" -or $cleared.oldText -ne "false" -or
        $serverClean.oldArea -ne "false" -or $serverClean.oldView -ne "false" -or
        $serverClean.oldUnit -ne "false") {
      throw "Handoff 旧船或头顶 UI 未清理干净"
    }
    $spec = [ordered]@{
      entry = [string]$savedOld.entry; voyage = [string]$savedOld.voyage; op = [string]$savedOld.op
      epoch = [int64]$savedOld.epoch; weapon = [string]$savedOld.weapon; aimMode = [string]$savedOld.aimMode
      hasTarget = ($savedOld.hasTarget -eq "true")
      inputSeq = [int64]$inputPacket.seq; inputEpoch = [int64]$inputPacket.epoch
      dirX = ConvertFrom-C3Double $inputPacket.x; dirZ = ConvertFrom-C3Double $inputPacket.z
      throttle = ConvertFrom-C3Double $inputPacket.throttle
      dx = ConvertFrom-C3Double $savedOld.dx; dz = ConvertFrom-C3Double $savedOld.dz
      range = ConvertFrom-C3Double $savedOld.range
      tx = ConvertFrom-C3Double $savedOld.tx; ty = ConvertFrom-C3Double $savedOld.ty
      tz = ConvertFrom-C3Double $savedOld.tz
    }
    $specLua = ConvertTo-C3LuaLiteral $spec
    $stale = Wait-C3Counter server "replay_recorded($specLua)" M1_STALE
    if ($stale.action -ne "reject" -or $stale.reason -cne "stale_entry" -or $stale.unchanged -ne "true" -or
        $stale.controlReason -cne "stale_entry" -or $stale.authReason -cne "stale_entry" -or
        $stale.controlSeq -cne $inputPacket.seq -or $stale.noReceipt -ne "true" -or $stale.op -cne $savedOld.op) {
      throw "上一局操舵或武器操作重放未失效 $($stale | ConvertTo-Json -Compress)"
    }
    $first = Read-ContestGrowth
    $second = Read-ContestGrowth
    foreach ($role in "A", "B") {
      if ($first[$role].schema -ne "2" -or $first[$role].choices -ne "0") { throw "$role 存档版本或候选异常" }
      foreach ($field in $first[$role].Keys) {
        if ($first[$role][$field] -cne $second[$role][$field]) {
          throw "$role 连续两次读回 $field 变化 $($first[$role][$field]) → $($second[$role][$field])"
        }
      }
    }
    Save-C3Step "handoff" @{
      A = $a; B = $b; PC = $pc; old = @{ entry = $savedOld.entry; voyage = $savedOld.voyage }
      clean = $cleared; serverClean = $serverClean; replay = $stale; first = $first; second = $second
    }
    $report.contest.passed = $true
    $report.c3.passed = $true
  } finally {
    Invoke-DuelCode client "local m=require('client.main') if m.contestProbe then m.contestProbe.stop() end return m.weaponProbe.stop()" | Out-Null
    $report.contest.cleanup = Wait-Duel {
      $line = Invoke-DuelCode server "local p=require('server.main').contestProbe return p and p.stop() or 'absent'"
      if ($line -eq "absent" -or $line -match " clean=true ") { return $line }
    } "回收续测机器人"
  }
}
