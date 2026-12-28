function Read-C3Profiles {
  Invoke-DuelCode server "return require('server.main').contestProbe.verify()" | Out-Null
  $lines = Wait-Duel {
    $fresh = Invoke-DuelCode server "return require('server.main').contestProbe.fresh"
    if ($fresh -ne "pending") { return $fresh }
  } "双档读回"
  $rows = $lines -split "\r?\n"
  if ($rows.Count -ne 2) { throw "双档回执不全 $lines" }
  $a = Read-ProbeFields $rows[0] A
  $b = Read-ProbeFields $rows[1] B
  if ($a.balance -ne "320" -or $a.ammo -ne "2" -or $a.owned.Split(",") -notcontains "2" -or $a.inCount -ne "2" -or
      $b.history -ne "2" -or $b.outCount -ne "2" -or -not $a.xp -or [double]$a.xp -ne 0) {
    throw "双档装备、余额或两次击沉记录异常 $lines"
  }
  return @{ A = $a; B = $b }
}

function Read-C3Growth {
  $pair = Read-C3Profiles
  $a, $b = $pair.A, $pair.B
  if ($a.skills -ne "10,19" -or $a.level -ne "2" -or $a.history -ne "0" -or $b.balance -ne "50" -or
      $a.incoming -cne "$($b.lastDeath)/credited/60/200") {
    throw "续测档和阵亡记录不符 $($pair | ConvertTo-Json -Compress)"
  }
  foreach ($i in 1, 2) {
    $id, $route, $voyage = $b["death$i"].Split("/")
    if (-not $id -or -not $voyage -or $route -ne "normal" -or $a["credit$i"] -cne "$id/credited/60/200") {
      throw "第 $i 笔击沉未与乙的普通复活对齐 $id"
    }
  }
  return $pair
}

function Wait-C3Counter([string]$Side, [string]$Call, [string]$Prefix) {
  return Wait-Duel {
    $line = Invoke-DuelCode $Side "return require('$Side.main').contestProbe.counter.$Call"
    if ($line -ne "waiting") { return Read-ProbeFields $line $Prefix }
  } "$Side $Call" 25
}

function Invoke-C3Rejoin {
  $old = $report.contest.steps[-1].A
  $other = Wait-Contest B @{ balance = 50; hp = 500; hull = "true" }
  foreach ($side in "client", "server") { Read-DuelProbe $side m1_counter_probe | Out-Null }
  $watch = Wait-C3Counter client "watch('$($old.voyage)')" M1_WATCH
  if (($PlayerSide -eq "B" -and $watch.bar -ne "true") -or $watch.voyage -cne $old.voyage) {
    throw "离场前未见甲的血条或航次不符"
  }
  Save-C3Step "watch" @{ old = $watch; B = $other } -Screenshot
  $counter = "require('server.main').contestProbe.counter"
  Invoke-DuelCode server "return $counter.leave('$($old.voyage)')" | Out-Null
  $released = Wait-C3Counter server "released()" M1_RELEASE
  if ($released.entry -cne $old.entry -or $released.voyage -cne $old.voyage) { throw "离场的船与甲不符" }
  if ($PlayerSide -eq "B") { $null = Wait-C3Counter client "cleared()" M1_CLEARED }
  Save-C3Step "release" $released
  Invoke-DuelCode server "return $counter.join()" | Out-Null
  if ($PlayerSide -eq "A") {
    Invoke-DuelCode client "return require('client.main').runtime:retry_sync().action" | Out-Null
  }
  $fresh = Wait-C3Counter server "restored()" M1_RESTORED
  if ($PlayerSide -eq "A") {
    $serverEntry, $serverVoyage = $fresh.entry, $fresh.voyage
  } else {
    $report.contest.botEntry = $fresh.entry
  }
  $cleared = Wait-C3Counter client "cleared()" M1_CLEARED
  if ($PlayerSide -eq "A") {
    Invoke-DuelCode client "return require('client.main').contestProbe.replay_control()" | Out-Null
  }
  $stale = Wait-C3Counter server "replay()" M1_STALE
  if ($stale.reason -cne "stale_entry" -or $stale.moving -ne "false" -or [int]$stale.seq -ge 100000 -or
      $old.operations.Split(",") -cnotcontains $stale.op) {
    throw "旧输入或武器操作未失效 $($stale | ConvertTo-Json -Compress)"
  }
  $a = Wait-Contest A @{
    entry = $fresh.entry; voyage = $fresh.voyage; level = 2; skills = "10,19"; balance = 320
    hp = 600; maxHp = 600; ammo = 2; xp = 0; goal = 150; streak = 0; bounty = 70; reload = 5; hull = "true"
  }
  $b = Wait-Contest B @{ entry = $other.entry; voyage = $other.voyage; balance = 50; hp = 500; hull = "true" }
  $self = if ($PlayerSide -eq "A") { $a } else { $b }
  $pc = Wait-Contest PC @{
    entry = $self.entry; voyage = $self.voyage; hp = [int]$self.hp; wallet = $self.balance
    chosen = $self.skills; bounty = $self.bounty; streak = $self.streak; controllable = "true"
  }
  $profiles = Read-C3Growth
  Save-C3Step "rejoin" @{
    A = $a; B = $b; PC = $pc; old = $cleared; replay = $stale; profiles = $profiles
  } -Screenshot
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
  Save-C3Step "counter_start" @{ A = $victim; B = $killer } -Screenshot
  $health = if ($Ending -eq "Before") { @(300, 180, 0) } else { @(380, 260, 40, 0) }
  for ($round = 1; $round -le $health.Count; $round++) {
    Send-C3Volley cannon
    if ($round -in 1, 3) { Send-C3Volley torpedo }
    $hit = Wait-Contest A @{ hp = $health[$round - 1] }
    $shots = Invoke-DuelCode server "return require('server.main').contestProbe.story.shots()"
    Save-C3Step "counter_$round" @{ A = $hit; shots = $shots } -Screenshot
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
  Save-C3Step "frozen" @{ A = $dead; B = $won; PC = $pc; at = $sunk.sunkAt } -Screenshot
  $alive = Wait-Contest A @{
    entry = $victim.entry; hp = 500; maxHp = 500; level = 1; xp = 0; goal = 100; skills = "10"
    balance = 320; ammo = 2; reload = 6; history = 1; lastDeath = $dead.death; removed = 19; death = "nil"
    hull = "true"; route = "normal"; shieldDuration = 5
  } 30
  $profiles = Read-C3Profiles
  if ($alive.voyage -eq $victim.voyage -or [double]$alive.spawned -lt [double]$dead.reviveAt -or
      $profiles.A.lastDeath -cne $dead.death -or $profiles.A.removed -ne "19" -or $profiles.A.skills -ne "10" -or
      $profiles.A.level -ne "1" -or $profiles.A.history -ne "1" -or $profiles.B.incoming -cne $won.incoming -or
      $profiles.B.balance -ne "$balance" -or [double]$profiles.B.xp -ne 75) {
    throw "甲复活或乙反杀的持久账不符 $($profiles | ConvertTo-Json -Compress)"
  }
  if ($PlayerSide -eq "A") {
    $pc = Wait-Contest PC @{ voyage = $alive.voyage; hp = 500; wallet = 320; chosen = "10"; reload = 6 }
  }
  $writes = Invoke-DuelCode server "return require('server.main').contestProbe.writes()"
  Save-C3Step "revived" @{ A = $alive; B = $won; PC = $pc; profiles = $profiles; writes = $writes } -Screenshot
}

function Invoke-C3Ending {
  $report.contest.ending = $Ending
  $bSide = if ($PlayerSide -eq "A") { "server" } else { "client" }
  Move-Contest 'return' $bSide
  if ($Ending -ne "Before") { Invoke-C3Rejoin }
  if ($Ending -eq "After") {
    Move-Contest redeploy server
    Move-Contest close client
  }
  if ($Ending -ne "Rejoin") { Invoke-C3Counter }
  $report.c3.passed = $true
}

function Confirm-C3Handoff {
  $report.contest = @{ initial = $report.runtime.server }
  $buttons = Read-ProbeFields (Read-DuelProbe client m1_weapon_probe) M1_A3
  try {
    foreach ($side in "server", "client") { Read-DuelProbe $side m1_contest_probe | Out-Null }
    $a = Wait-Contest A @{ balance = 320; level = 2; xp = 0; goal = 150; skills = "10,19"; streak = 0; bounty = 70 }
    $b = Wait-Contest B @{ balance = 50; history = 2; hp = 500 } 25
    $pc = Wait-Contest PC @{ chosen = "10,19"; wallet = 320; goal = 150; progress = 0; hp = 600 }
    $first = Read-C3Growth
    $second = Read-C3Growth
    foreach ($role in "A", "B") {
      if ($first[$role].schema -ne "2" -or $first[$role].choices -ne "0") { throw "$role 存档版本或候选异常" }
      foreach ($field in $first[$role].Keys) {
        if ($first[$role][$field] -cne $second[$role][$field]) {
          throw "$role 连续两次读回 $field 变化 $($first[$role][$field]) → $($second[$role][$field])"
        }
      }
    }
    Save-C3Step "handoff" @{ A = $a; B = $b; PC = $pc; first = $first; second = $second } -Screenshot
    $report.c3.passed = $true
  } finally {
    Invoke-DuelCode client "local m=require('client.main') if m.contestProbe then m.contestProbe.stop() end return m.weaponProbe.stop()" | Out-Null
    $report.contest.cleanup = Wait-Duel {
      $line = Invoke-DuelCode server "local p=require('server.main').contestProbe return p and p.stop() or 'absent'"
      if ($line -eq "absent" -or $line -match " clean=true ") { return $line }
    } "回收续测机器人"
  }
}
