# m0_smoke.ps1 -Contest。每个隔离域仅从两份初始主档开始。
function Confirm-ContestStart {
  $report.phase = "contest_preflight"
  $botSide = if ($PlayerSide -eq "A") { "B" } else { "A" }
  $report.contest = [ordered]@{ steps = @(); passed = $false; playerSide = $PlayerSide; botSide = $botSide }
  Save-Report
  $initial = Wait-Duel {
    $line = Invoke-DuelCode server @'
local m = require("server.main")
local scope = m.profileBridge.isolation.testScope
assert(scope:match("^m1_contest_%w+$"), "七步剧本需要 Studio 专用 m1_contest_ 隔离域")
for _, actor in pairs(m.runtime.registry.sessionsByAccount) do
  local g = actor.combat and actor.combat.growth
  if actor.actorKind == "player" and g then
    assert(actor.voyageId and not actor.combat.death and #g.skills == 0 and g.balance == 0
      and g.level == 1 and g.experience == 0, "该隔离档已有进度，请先核对原回执并另选新域")
    return "M1_START scope=" .. scope .. " run=" .. m.runtime.banner.runId .. " entry=" .. actor.entryId
      .. " crossGap=" .. require("server.rules.duel_bot").DISTANCE_METERS
  end
end
return "waiting"
'@
    if ($line -ne "waiting") { return Read-ProbeFields $line M1_START }
  } "首选前未读到初始主档" 30
  $report.contest.initial = $initial
  Save-Report
}

function Read-Contest([string]$Side) {
  $who = if ($Side -eq "PC") { "client" } else { "server" }
  $call = if ($Side -eq "PC") { "read('PC')" } else { "role_read('$Side')" }
  $line = Invoke-DuelCode $who "return require('$who.main').contestProbe.$call"
  $state = Read-ProbeFields $line M1_CONTEST
  $run = if ($who -eq "client") { $buttons.run } else { $report.contest.initial.run }
  $entry = if ($Side -eq "PC" -or $Side -eq $PlayerSide) { $serverEntry } else { $report.contest.botEntry }
  if ($state.run -cne $run -or ($entry -and $state.entry -cne $entry)) { throw "运行或入场已切换 $line" }
  if ($state.pcSide -and $state.pcSide -ne $PlayerSide) { throw "探针身份映射与 PlayerSide 不符 $line" }
  return $state
}

function Wait-Contest([string]$Side, $Expected, [int]$Seconds = 12) {
  $until = [DateTime]::UtcNow.AddSeconds($Seconds)
  do {
    $actual = Read-Contest $Side
    $mismatch = $null
    foreach ($name in $Expected.Keys) {
      $value = $Expected[$name]
      $observed = $actual[$name]
      if ($value -is [int]) { $observed = $observed -as [double] }
      if ($null -eq $observed -or $observed -cne $value) {
        $mismatch = "$Side.$name 预期 $value，实测 $($actual[$name])"
        break
      }
    }
    if (-not $mismatch) { return $actual }
    Start-Sleep -Milliseconds 200
  } while ([DateTime]::UtcNow -lt $until)
  throw "七步剧本超时 $mismatch"
}

function Move-Contest([string]$Leg, [string[]]$Sides) {
  $target = ""
  if ($Leg -in "cross", "close", "return") {
    $a = Read-Contest A
    $target = ", $($a.x), $($a.z), $($report.contest.initial.crossGap)"
  }
  foreach ($side in $Sides) {
    Invoke-DuelCode $side "return require('$side.main').contestProbe.story.sail('$Leg'$target)" | Out-Null
  }
  foreach ($side in $Sides) {
    Wait-Duel {
      $line = Invoke-DuelCode $side "return require('$side.main').contestProbe.story.read()"
      $route = Read-ProbeFields $line M1_STORY
      if ($route.error -ne "nil" -or $route.leg -cne $Leg) { throw "航段异常 $line" }
      if ($route.done -eq "true") { return $route }
    } "$side 未驶到 $Leg" 48 | Out-Null
  }
}

function Save-ContestStep([string]$Name, $ExpectedA, $ExpectedB, [string]$Resume) {
  $a = Wait-Contest A $ExpectedA
  $b = Wait-Contest B $ExpectedB
  $pcRole = if ($PlayerSide -eq "A") { $a } else { $b }
  $pc = Wait-Contest PC @{
    hp = [int]$pcRole.hp; maxHp = [int]$pcRole.maxHp; wallet = $pcRole.wallet; ammo = $pcRole.ammo
    chosen = $pcRole.chosen; progress = [int]$pcRole.progress; streak = $pcRole.streak; bounty = $pcRole.bounty
  }
  $steps = $report.contest.steps
  $before = if ($steps.Count) { $steps[-1].after } else { @{ A = $a.balance; B = $b.balance } }
  if ($Name -eq "berths" -and (-not $a.operations -or -not $b.operations)) { throw "缺少首选操作编号" }
  $file = if ($Name -eq "ammo" -and $PlayerSide -eq "B") { "contest_b_observing.png" } else { "contest_$Name.png" }
  $shot = Capture-ValidShot $file
  if (-not $shot.valid) { throw "$Name 截图无效" }
  $report.contest.steps += [ordered]@{
    step = $steps.Count + 1; name = $Name; before = $before; after = @{ A = $a.balance; B = $b.balance }
    A = $a; B = $b; PC = $pc; screenshot = $shot.file; recovery = $Resume
    shots = Invoke-DuelCode server "return require('server.main').contestProbe.story.shots()"
    writes = Invoke-DuelCode server "return require('server.main').contestProbe.writes()"
  }
  $report.phase = "contest_$Name"
  Save-Report
  Write-Host "[M1-B] $Name 甲 $($a.hp)/$($a.maxHp) $($a.balance) 万贝里，乙 $($b.hp)/$($b.maxHp) $($b.balance) 万贝里"
}

function Confirm-ContestClaim([string]$Id) {
  if ($Id -cnotmatch '^[A-Za-z0-9:-]+$') { throw "无效拾取编号 $Id" }
  $server = Read-ProbeFields (Invoke-DuelCode server "return require('server.main').contestProbe.claim_status('$Id')") M1_COLLECTED
  $client = Read-ProbeFields (Invoke-DuelCode client "return require('client.main').contestProbe.claim_status('$Id')") M1_COLLECTED
  if ($server.id -cne $Id -or $client.id -cne $Id -or $server.inArea -ne "false" -or $server.inPool -ne "false" -or
      $client.inArea -ne "false" -or $client.model -ne "false" -or $client.claims -ne "1") {
    throw "拾取对象未唯一回收 $Id 服务端 $($server | ConvertTo-Json -Compress) 客户端 $($client | ConvertTo-Json -Compress)"
  }
  return @{ server = $server; client = $client }
}

function Replay-ContestPurchase {
  $operation = Invoke-DuelCode client "return require('client.main').contestProbe.replay_purchase()"
  return Wait-Duel {
    $reply = Invoke-DuelCode client "return require('client.main').contestProbe.purchaseReply"
    if ($reply -ceq $operation) { return $reply }
  } "同号重交购买未收到原回执 $operation"
}

function Buy-ContestAmmo {
  if ($PlayerSide -ne "A") {
    $cannonBefore = $report.contest.steps[-1].A.cannon
    Invoke-DuelCode server "return require('server.main').contestProbe.bot_action('purchase_ammo')" | Out-Null
    Wait-Contest A @{ balance = 200; wallet = 200 } | Out-Null
    $replayLine = Wait-Duel {
      $line = Invoke-DuelCode server "return require('server.main').contestProbe.replay_bot_action('purchase_ammo')"
      $fields = Read-ProbeFields $line M1_BOT_ACTION
      $nowA = Read-Contest A
      if ([int]$nowA.balance -ne 200 -or [int]$nowA.wallet -ne 200) { throw "实心弹重交改变了余额 $line" }
      if ($fields.result -eq "replay" -or ($fields.result -eq "receipt" -and $fields.accepted -eq "true")) {
        return $line
      }
    } "机器人甲原号重交购买未落账" 15
    $report.contest.purchase = (Read-ProbeFields $replayLine M1_BOT_ACTION).op
    $ownedA = Wait-Contest A @{ balance = 200 }
    if ($ownedA.owned.Split(",") -notcontains "2") { throw "机器人甲主档未持有实心弹" }
    Invoke-DuelCode server "return require('server.main').contestProbe.bot_action('select_ammo')" | Out-Null
    $selectedA = Wait-Contest A @{ ammo = 2; wallet = 200 }
    if ($selectedA.cannon -ne $cannonBefore) { throw "买弹或切弹改变了原有装填截止时间" }
    return
  }
  foreach ($key in "entry", "buy2") {
    $shop = Read-ProbeFields (Read-DuelProbe client m1_shop_probe) M1_SHOP
    Send-WeaponTouch $key tap $shop["${key}_px"]
  }
  $purchased = Wait-Contest PC @{ wallet = 200 }
  $report.contest.purchase = Replay-ContestPurchase
  $shop = Read-ProbeFields (Read-DuelProbe client m1_shop_probe) M1_SHOP
  if ($shop.owned -ne "1,2" -or $shop.balance -ne 200) { throw "实心弹重交后账面异常" }
  $receipt = Capture-ValidShot "contest_shop.png"
  if (-not $receipt.valid) { throw "甲购买实心弹截图无效" }
  Send-WeaponTouch close tap $shop.close_px
  Send-WeaponTouch solid
  $selected = Wait-Contest PC @{ ammo = 2; wallet = 200 }
  if (-not $purchased.cannon -or $selected.cannon -ne $report.contest.steps[-1].A.cannon) {
    throw "买弹或切弹改变了原有装填截止时间"
  }
}

function Invoke-ContestKill([int]$Count) {
  $target = Wait-Contest B @{ hp = 500; hull = "true"; balance = 50 }
  if ($target.shield -ne "nil" -and [double]$target.time -lt [double]$target.shield) {
    throw "护盾尚未到期"
  }
  if ($PlayerSide -eq "A") {
    Send-WeaponTouch cannon
    Send-WeaponTouch torpedo
    Wait-Contest B @{ hp = 160 } | Out-Null
    Wait-Duel {
      $view = Read-Gestures
      if ([double]$view.cannonCd -le 0) { return $view }
    } "等待实心弹装填" | Out-Null
    Send-WeaponTouch cannon
  } else {

    foreach ($weapon in "cannon", "torpedo") {
      $shot = Invoke-DuelCode server "return require('server.main').contestProbe.fire('$weapon')"
      if ($shot -notmatch ":salvo:") { throw "机器人甲$weapon 开炮失败 $shot" }
    }
    Wait-Contest B @{ hp = 160 } | Out-Null
    Wait-Duel {
      $a = Read-Contest A
      if ($a.cannon -eq "nil" -or [double]$a.time -ge [double]$a.cannon + 0.05) { return $a }
    } "等待机器人甲实心弹装填" | Out-Null
    $secondShot = Invoke-DuelCode server "return require('server.main').contestProbe.fire('cannon')"
    if ($secondShot -notmatch ":salvo:") { throw "机器人甲补射开炮失败 $secondShot" }
  }
  $dead = Wait-Contest B @{ hp = 0; hull = "false"; outCount = $Count }
  $sunk = Read-ProbeFields (Invoke-DuelCode server "return require('server.main').contestProbe.story.read()") M1_STORY
  if ([math]::Abs([double]$dead.reviveAt - [double]$sunk.sunkAt - 15) -gt 0.001) { throw "回港倒计时偏离 15 秒" }
  $winner = Wait-Contest A @{ balance = 200 + 60 * $Count; streak = $Count }
  if (-not $winner.incoming.StartsWith($dead.death + "/credited/")) { throw "击沉对账编号不匹配" }
  $report.contest.deaths += @{ B = $dead; A = $winner; at = $sunk.sunkAt }
  $report.phase = "contest_death_$Count"
  Save-Report
  if ($Count -eq 2) {
    if ($PlayerSide -eq "A") {
      Wait-Contest PC @{ choices = "2,6,19"; hp = 520 } | Out-Null
      $skills = Read-ProbeFields (Read-DuelProbe client m1_progression_probe) M1_PROGRESS
      if (-not $skills.skill19_px) { throw "缺少 19 号技能" }
      $shot = Capture-ValidShot "contest_choice.png"
      if (-not $shot.valid) { throw "升级选卡截图无效" }
      Send-WeaponTouch skill19 tap $skills.skill19_px
    } else {
      $offered = Wait-Contest A @{ choices = "2,6,19"; hp = 520 }
      $observer = Wait-Contest PC @{ death = $dead.death; hp = 0 }
      $shot = Capture-ValidShot "contest_b_sunk.png"
      if (-not $shot.valid) { throw "观察方乙的阵亡画面无效" }
      $receipt = Invoke-DuelCode server "return require('server.main').contestProbe.bot_action('choose_skill')"
      $action = Read-ProbeFields $receipt M1_BOT_ACTION
      $result = Wait-Contest A @{ chosen = "10,19" } 20
      if ($result.operations.Split(",") -cnotcontains $action.op) { throw "甲的选卡操作未受理 $receipt" }
      $report.contest.botChoice = @{
        choices = $offered.choices; chosen = $result.chosen; operation = $action.op; observerDeath = $observer.death
      }
    }
  }
  if ($Scenario) {
    $advance = Skip-C3RevivalWait $dead.death
    if ([math]::Abs([double]$advance.deadline - [double]$dead.reviveAt) -gt 0.01) { throw "乙复活截止变化" }
    $report.contest.deaths[-1].revival = $advance
  }
  $restored = Wait-Contest B @{
    history = $Count; lastDeath = $dead.death; shieldDuration = 5
    hp = 500; balance = 50; hull = "true"; level = 1; death = "nil"
  } 25
  $report.contest.deaths[-1].spawned = $restored.spawned
  if ($restored.voyage -eq $target.voyage -or $restored.route -ne "normal" -or
      [double]$restored.spawned -lt [double]$dead.reviveAt) {
    throw "普通复活的出船编号或时刻不符"
  }
}

function Read-ContestSettlement {
  Invoke-DuelCode server "return require('server.main').contestProbe.verify()" | Out-Null
  $lines = Wait-Duel {
    $fresh = Invoke-DuelCode server "return require('server.main').contestProbe.fresh"
    if ($fresh -ne "pending") { return $fresh }
  } "双档读回"
  $rows = $lines -split "\r?\n"
  if ($rows.Count -ne 2) { throw "双档回执不全 $lines" }
  $a = Read-ProbeFields $rows[0] A
  $b = Read-ProbeFields $rows[1] B
  if ($a.growthXpQuarters -ne "0" -or $a.balance -ne "320" -or $a.ammo -ne "2" -or $a.owned.Split(",") -notcontains "2" -or $a.inCount -ne "2" -or
      $b.history -ne "2" -or $b.outCount -ne "2" -or -not $a.xp -or [double]$a.xp -ne 0) {
    throw "双档装备、余额或两次击沉记录异常 $lines"
  }
  return @{ A = $a; B = $b; raw = $lines }
}

function Read-ContestGrowth {
  $pair = Read-ContestSettlement
  $a, $b = $pair.A, $pair.B
  if ($a.skills -ne "10,19" -or $a.level -ne "2" -or $a.history -ne "0" -or $b.balance -ne "50" -or
      $a.incoming -cne "$($b.lastDeath)/credited/60/200") {
    throw "续测档和阵亡记录不符 $($pair | ConvertTo-Json -Compress)"
  }
  foreach ($i in 1, 2) {
    $id, $route, $voyage = $b["death$i"].Split("/")
    if (-not $id -or -not $voyage -or $route -ne "normal" -or
        $a["credit$i"] -cne "$id/credited/60/200" -or $b["debit$i"] -cne "$id/confirmed/60/200") {
      throw "第 $i 笔击沉未与乙的普通复活对齐 $id"
    }
  }
  return $pair
}

function Confirm-ContestProfiles {
  $profiles = Read-ContestGrowth
  $a, $b = $profiles.A, $profiles.B
  foreach ($i in 1, 2) {
    if ($b["death$i"].Split("/")[0] -cne $report.contest.deaths[$i - 1].B.death) {
      throw "第七步的第 $i 次阵亡与实弹记录不符"
    }
  }
  $summary = [ordered]@{
    scope = $report.contest.initial.scope; session = $report.play_session; server = $report.contest.initial.run
    playerSide = $PlayerSide
    A = $a; B = $b; deathIds = @($report.contest.deaths | ForEach-Object { $_.B.death })
    checkpoint = $report.contest.steps[-1]
  }
  $summary | ConvertTo-Json -Depth 8 | Out-File -LiteralPath (Join-Path $OutDir "step7.json") -Encoding utf8NoBOM -NoClobber
  $report.contest.profiles = $profiles.raw
}

function Invoke-Contest {
  $report.contest.deaths = @()
  $report.phase = "contest_start"
  Save-Report
  try {
    $buttons = Read-ProbeFields (Read-DuelProbe client m1_weapon_probe) M1_A3
    if ($buttons.entry -cne $report.contest.initial.entry -or $buttons.voyage -cne $serverVoyage) {
      throw "首包与当前操控船不一致"
    }
    Read-DuelProbe client m1_combat_probe | Out-Null
    Read-DuelProbe client m1_shop_probe | Out-Null
    foreach ($side in "server", "client") {
      Read-DuelProbe $side m1_contest_probe | Out-Null
      Invoke-DuelCode $side "require('$side.main').contestProbe.set_player_side('$PlayerSide') return 'bound'" | Out-Null
      Read-DuelProbe $side m1_helm_probe | Out-Null
      Read-DuelProbe $side m1_story_probe | Out-Null
    }
    $initial = @{ chosen = "10"; level = 1; hp = 500; xp = 0; balance = 0; streak = 0; hull = "true" }
    $bPlatform = if ($PlayerSide -eq "B") { "client" } else { "server" }
    $aPlatform = if ($PlayerSide -eq "A") { "client" } else { "server" }
    $bot = Wait-Contest $report.contest.botSide $initial 25
    $report.contest.botEntry = $bot.entry
    $player = Wait-Contest $PlayerSide $initial
    if ([math]::Abs([double]$player.x - [double]$bot.x) -lt 5) { throw "同港泊位重叠" }
    Save-ContestStep "berths" $initial $initial "首选已写入。核对两个入场与航次编号后再出港。"

    $start = Read-ShipPose server
    foreach ($point in $start.approach.Split("|")[0..5]) {
      $x, $z = $point.Split(",")
      Move-ShipAxis x $x
      Move-ShipAxis z $z
    }
    Move-Contest depart @($bPlatform, $aPlatform)
    $report.contest.approach = Capture-ValidShot "contest_approach.png"
    if (-not $report.contest.approach.valid) { throw "拾瓶前截图无效" }
    Move-Contest race @($bPlatform, $aPlatform)
    Save-ContestStep "bottle" @{ balance = 0 } @{ balance = 50; row = 11; status = "confirmed" } "按乙拾取批号核账，离开本局则用新域从首选重建。"

    Move-Contest island @($aPlatform, $bPlatform)
    if ($PlayerSide -eq "A") {
      Send-WeaponTouch cannon
    } else {
      $botVolley = Invoke-DuelCode server "return require('server.main').contestProbe.fire('cannon')"
      if ($botVolley -notmatch ":salvo:") { throw "机器人甲宝箱开炮失败 $botVolley" }
      Send-WeaponTouch cannon
    }
    $report.contest.volley = Capture-ValidShot "contest_salvo.png"
    if (-not $report.contest.volley.valid) { throw "争夺齐射截图无效" }
    Save-ContestStep "chest" @{ balance = 300; row = 2; status = "confirmed"; salvos = 0 } @{ balance = 50 } "核对甲的宝箱批号和双方霰弹编号，同一批次只入账一次。"
    $bottle = $report.contest.steps[1]
    $chest = $report.contest.steps[-1]
    if ($bottle.PC.claim -cne "$($bottle.B.pickupId)/$($bottle.B.voyage)" -or
        $chest.PC.claim -cne "$($chest.A.pickupId)/$($chest.A.voyage)" -or $chest.PC.chestModel) {
      throw "客户端领取归属或宝箱回收不符"
    }
    $shots = $chest.shots -split "\r?\n"
    if ($shots.Count -ne 2 -or $shots[0] -notmatch "^A .* grape " -or $shots[1] -notmatch "^B .* grape " -or
        [double]$shots[0].Split(" ")[-1] -ge [double]$shots[1].Split(" ")[-1] -or
        [math]::Abs([double]$chest.A.respawn - [double]$chest.A.pickupAt - 180) -gt 0.001) {
      throw "争宝先手、双方齐射或宝箱刷新时间异常"
    }
    Buy-ContestAmmo
    Save-ContestStep "ammo" @{ ammo = 2; balance = 200 } @{ balance = 50 } "先核对原购买编号与余额。写入已确认时沿用原号重交。"

    Move-Contest cross $aPlatform
    Move-Contest cross $bPlatform
    $reply = $null
    if ($PlayerSide -eq "A") {
      $reply = Invoke-DuelCode server "return require('server.main').contestProbe.fire()"
      if ($reply -notmatch ":salvo:") { throw "乙开炮失败 $reply" }
    } else {
      Send-WeaponTouch cannon
    }
    Wait-Contest A @{ hp = 420 } | Out-Null
    Move-Contest close $bPlatform
    Save-ContestStep "crossfire" @{ hp = 420; balance = 200 } @{ hp = 500; balance = 50 } "核对两次伤害和原齐射编号，已命中则继续首沉。"
    $hits = Invoke-DuelCode client "return require('client.main').combatProbe.read()"
    if (-not $reply) {
      $salvosB = @($report.contest.steps[-1].shots -split "\r?\n" | Where-Object { $_ -match "^B .* grape " })
      if ($salvosB.Count -lt 2) { throw "缺少乙的第 5 步齐射记录" }
      $reply = ($salvosB[-1] -split "\s+")[2]
    }
    $aVoyage = $report.contest.steps[-1].A.voyage
    if ($hits -notmatch "salvo=$reply index=1 target=$aVoyage hp=460" -or
        $hits -notmatch "salvo=$reply index=2 target=$aVoyage hp=420") { throw "缺少乙的两次逐发伤害" }
    $report.contest.hits = $hits

    Invoke-ContestKill 1
    Save-ContestStep "first" @{ hp = 420; balance = 260; xp = 50; goal = 100; streak = 1 } @{
      balance = 50; hp = 500; history = 1
    } "按首次阵亡编号核对两档与新航次。等护盾过期并驶离港口。"
    Move-Contest 'return' $bPlatform
    Invoke-ContestKill 2
    Save-ContestStep "second" @{
      level = 2; hp = 520; maxHp = 600; ammo = 2; skills = "10,19"; goal = 150; xp = 0
      balance = 320; earned = 120; streak = 2; bounty = 105; reload = 5
    } @{ balance = 50; hp = 500; history = 2 } "核对两次阵亡编号和 step7.json。离场前反杀用同局，其他分支用独立域。"
    $report.contest.bottleClaim = Confirm-ContestClaim $bottle.B.pickupId
    $report.contest.chestClaim = Confirm-ContestClaim $chest.A.pickupId
    Confirm-ContestProfiles
    $report.contest.passed = $true
    Save-Report
    if ($Ending -ne 'None') { Invoke-C3Ending }
  } finally {
    $status = Get-EditorStatus
    if ($status.in_game_runtime -and $status.play_session -ceq $report.play_session) {
      Invoke-DuelCode client @'
local m = require("client.main")
for _, name in ipairs({ "contestProbe", "shopProbe", "combatProbe", "weaponProbe" }) do
  if m[name] then m[name].stop() end
end
return "stopped"
'@ | Out-Null
      if ($KeepPlaying -and $report.contest.passed) {
        Invoke-DuelCode server "require('server.main').contestProbe.story.stop() return 'ready'" | Out-Null
      } else {
        $report.contest.cleanup = Wait-Duel {
          $line = Invoke-DuelCode server "local p=require('server.main').contestProbe return p and p.stop() or 'absent'"
          if ($line -eq "absent" -or $line -match " clean=true ") { return $line }
        } "清理机器人、租约与泊位"
      }
    }
    Save-Report
  }
}
