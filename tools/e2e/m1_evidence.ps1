function Read-M1Json([string]$Path) {
  return Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
}

function Save-M1Json([string]$Path, $Data) {
  $temporary = "$Path.$PID.tmp"
  $Data | ConvertTo-Json -Depth 20 -WarningAction Stop | Set-Content -LiteralPath $temporary -Encoding utf8NoBOM
  [IO.File]::Move($temporary, $Path, $true)
}

function Confirm-M1Scope([string]$Name, $Row, $Summary) {
  $previous = $cases[$Name].previous
  if ($Name -eq "Default") {
    if ($Row.scope -cne "m0_test" -or $Summary.server_probe -notmatch 'botEnabled=false ') {
      throw "默认入口或机器人开关未恢复"
    }
    return
  }
  if ($Row.scope -cnotmatch '^m1_contest_[0-9a-f]{12}$') { throw "$Name 需要独立验收域" }
  if (-not $previous) { return }
  $source = $suite.runs[$previous]
  if (-not $source -or $source.scope -cne $Row.scope) { throw "$Name 须沿用 $previous 的隔离档" }
  $before = Read-M1Json (Join-Path $OutDir $source.folder "summary.json")
  $last = $Summary.c3.steps[-1].data
  switch ($Name) {
    "VoyageBack" {
      $progress = $before.voyage.samples[-1].server.progress
      if (-not $progress -or $Summary.server_probe -notmatch " progress=$progress " -or
          $Summary.client_probe -notmatch " snapProgress=$progress ") { throw "重进进度应为 $progress" }
    }
    "ShopBack" {
      $revived = $before.c3.steps | Where-Object { $_.name -eq "shop_revived" }
      if (-not $last.lastDeath -or $last.lastDeath -cne $revived.data.deathId) {
        throw "重进后的买弹阵亡编号不符 $($last.lastDeath)"
      }
    }
    "Handoff" {
      $savedStep = @($before.c3.steps | Where-Object { $_.name -eq "saved" })[0]
      $savedOld = $savedStep.data.old
      $previousProfiles = $savedStep.data.profiles
      $prevB = $before.contest.steps[-1].B
      if (-not $savedStep -or -not $previousProfiles -or $before.editor_state -ne "idle" -or
          $before.exitCheck.passed -ne $true -or $before.exitCheck.dirty -eq $true -or
          $Summary.play_session -ceq $source.session -or $Row.session -ceq $before.play_session -or
          $Summary.runtime.server.run -ceq $source.server -or $Row.server -ceq $before.runtime.server.run -or
          $Summary.runtime.client.run -ceq $source.client -or $Row.client -ceq $before.runtime.client.run -or
          $last.A.entry -ceq $savedOld.entry -or $last.A.voyage -ceq $savedOld.voyage -or
          $last.A.entry -ceq $last.old.entry -or $last.A.voyage -ceq $last.old.voyage -or
          $last.old.entry -cne $savedOld.entry -or $last.old.voyage -cne $savedOld.voyage -or
          $last.A.level -cne "2" -or $last.A.skills -cne "10,19" -or $last.A.ammo -cne "2" -or
          $last.A.owned.Split(",") -notcontains "2" -or $last.A.balance -cne "320" -or
          $last.A.wallet -cne "320" -or $last.A.streak -cne "0" -or $last.A.bounty -cne "70" -or
          [double]$last.A.hp -ne 600 -or [double]$last.A.maxHp -ne 600 -or [double]$last.A.xp -ne 0 -or
          [double]$last.A.progress -ne 0 -or [double]$last.A.goal -ne 150 -or
          $last.A.hull -ne "true" -or $last.A.death -cne "nil" -or $last.A.history -cne "0" -or
          $last.B.balance -cne "50" -or [double]$last.B.hp -ne 500 -or $last.B.hull -ne "true" -or
          $last.B.voyage -ceq $prevB.voyage -or
          $last.PC.entry -cne $last.A.entry -or $last.PC.voyage -cne $last.A.voyage -or
          $last.PC.wallet -cne "320" -or $last.PC.chosen -cne "10,19" -or $last.PC.controllable -ne "true" -or
          $last.PC.ownVisual -ne "true") {
        throw "Handoff 第八步新会话、新入场/新航次、PC 甲恢复或乙回场回执不符"
      }
      if ($last.clean.old -cne $savedOld.voyage -or $last.clean.bound -cne $last.A.voyage -or
          $last.clean.oldHull -ne "false" -or $last.clean.oldBar -ne "false" -or $last.clean.oldText -ne "false" -or
          $last.serverClean.oldArea -ne "false" -or $last.serverClean.oldView -ne "false" -or
          $last.serverClean.oldUnit -ne "false" -or $last.serverClean.bodies -ne "2" -or
          $last.serverClean.occupied -ne "2" -or
          $last.replay.action -cne "reject" -or $last.replay.reason -cne "stale_entry" -or
          $last.replay.controlReason -cne "stale_entry" -or $last.replay.authReason -cne "stale_entry" -or
          $last.replay.controlSeq -cne $savedStep.data.inputPacket.seq -or
          $last.replay.op -cne $savedOld.op -or $last.replay.unchanged -ne "true" -or
          $last.replay.noReceipt -ne "true" -or
          $before.contest.steps[-1].A.operations.Split(",") -cnotcontains $last.replay.op) {
        throw "Handoff 旧船、头顶 UI 清理或上一局真实操作失效不符"
      }
      foreach ($side in "A", "B") {
        foreach ($field in "level", "growthXpQuarters", "skills", "choices", "owned", "ammo", "balance",
            "diamonds", "autoOwned", "autoEnabled", "history", "lastDeath", "incoming", "outgoing") {
          $value = $previousProfiles[$side][$field]
          if ($null -eq $value -or $value -cne $last.first[$side][$field] -or $value -cne $last.second[$side][$field]) {
            throw "M2 续测档跨局回读 $side.$field 不符"
          }
        }
      }
      if (-not $last.B.lastDeath -or $last.B.lastDeath -cne $before.contest.deaths[-1].B.death) {
        throw "M2 续测档的乙阵亡编号不符 $($last.B.lastDeath)"
      }
    }
  }
}

function Confirm-M1Story([string]$Name, $Summary, $Step7) {
  $side = $cases[$Name].side
  $story = $Summary.contest
  if ($story.passed -ne $true -or $story.playerSide -cne $side -or $story.ending -cne $Name -or
      $story.initial.run -cne $Summary.runtime.server.run -or $story.initial.scope -cne $Summary.runtime.server.scope -or
      $Step7.session -cne $Summary.play_session -or $Step7.server -cne $story.initial.run -or
      $Step7.scope -cne $story.initial.scope -or $Step7.playerSide -cne $side -or $Step7.deathIds.Count -ne 2 -or
      $Step7.deathIds[0] -ceq $Step7.deathIds[1] -or $Step7.A.balance -ne "320" -or $Step7.B.balance -ne "50" -or
      $Step7.A.skills -ne "10,19" -or $Step7.A.owned.Split(",") -notcontains "2" -or
      $story.steps.Count -ne 7 -or $story.deaths.Count -ne 2 -or -not $story.purchase) {
    throw "$Name 争宝回执、角色或第七步隔离档不符"
  }
  $names = "berths bottle chest ammo crossfire first second"
  if (($story.steps.name -join " ") -cne $names) { throw "$Name 七步路线顺序异常" }
  $last = $story.steps[-1].A
  if ($last.level -ne "2" -or [double]$last.hp -ne 520 -or [double]$last.maxHp -ne 600 -or
      $last.streak -ne "2" -or $last.bounty -ne "105" -or $last.ammo -ne "2" -or
      -not $last.xp -or [double]$last.xp -ne 0 -or $last.goal -ne "150" -or
      $Step7.checkpoint.A.voyage -cne $last.voyage -or $Step7.checkpoint.A.entry -cne $last.entry) {
    throw "$Name 第七步生命、成长、连杀或航次不符"
  }
  foreach ($i in 0, 1) {
    $record = $story.deaths[$i]
    $death = $record.B.death
    $wait = $record.revival
    if ($wait.kind -cne "revival" -or $wait.death -cne $death -or $wait.paused -cne "false" -or
        $wait.run -cne $Summary.runtime.server.run -or $wait.scope -cne $Summary.runtime.server.scope -or
        [math]::Abs([double]$wait.deadline - [double]$record.at - 15) -gt 0.01 -or
        [double]$record.spawned -lt [double]$record.B.reviveAt) { throw "$Name 乙复活时间与死亡记录不符" }
    if (-not $death -or $death -cne $Step7.deathIds[$i] -or
        $story.deaths[$i].A.incoming -cne "$death/credited/60/200") {
      throw "$Name 第 $($i + 1) 笔击沉回执不符"
    }
  }
  foreach ($item in "bottle", "chest") {
    $claim = $story["${item}Claim"]
    $id = if ($item -eq "bottle") { $story.steps[1].B.pickupId } else { $story.steps[2].A.pickupId }
    if (-not $id -or $claim.server.id -cne $id -or $claim.client.id -cne $id -or $claim.client.claims -ne "1" -or
        $claim.server.inPool -ne "false" -or $claim.server.inArea -ne "false" -or
        $claim.client.inArea -ne "false" -or $claim.client.model -ne "false") { throw "$Name $item 重复领取或回收不完整" }
  }
  if ($side -eq "B" -and ($story.botChoice.observerDeath -cne $Step7.deathIds[1] -or
      $story.botChoice.choices -ne "2,6,19" -or $story.botChoice.chosen -ne "10,19" -or
      $last.operations.Split(",") -cnotcontains $story.botChoice.operation)) {
    throw "$Name 乙的阵亡与机器人甲的选卡回执不符"
  }
  foreach ($step in $story.steps) {
    $file = if ($step.name -eq "ammo" -and $side -eq "B") { "contest_b_observing.png" } else { "contest_$($step.name).png" }
    if ($step.screenshot -cne $file -or $step.A.run -cne $Step7.server -or $step.B.run -cne $Step7.server -or
        $step.PC.run -cne $Summary.runtime.client.run -or $step.PC.voyage -cne $step[$side].voyage -or
        -not $Summary.captures[$step.screenshot]) { throw "$Name 第 $($step.step) 步双端或截图不符" }
  }
  $data = @{}
  foreach ($step in $Summary.c3.steps) { $data[$step.name] = $step.data }
  if ($Name -eq "After") {
    $entry = $data.rejoin
    if ($data.watch.old.bar -ne "true" -or $data.watch.old.own -ne "false" -or
        $entry.old.oldBar -ne "false" -or $entry.old.oldText -ne "false") {
      throw "$Name 机器人甲的头顶节点与 PC 乙观察身份不符"
    }
    if ($data.release.lease -ne "false" -or $data.release.bodies -ne "1" -or $data.release.occupied -ne "1" -or
        $data.release.voyage -cne $last.voyage -or $entry.old.old -cne $last.voyage -or
        $entry.old.oldHull -ne "false" -or $entry.replay.moving -ne "false" -or
        $entry.replay.controlReason -cne "stale_entry" -or $entry.replay.authReason -cne "stale_entry" -or
        $entry.replay.unchanged -ne "true" -or $entry.replay.noReceipt -ne "true" -or
        $entry.replay.controlSeq -notmatch '^\d+$' -or [int64]$entry.replay.controlSeq -lt 1 -or
        $last.operations.Split(",") -cnotcontains $entry.replay.op -or
        $entry.A.voyage -ceq $last.voyage -or $entry.A.level -ne "2" -or $entry.A.skills -ne "10,19" -or
        $entry.A.ammo -ne "2" -or $entry.A.balance -ne "320" -or [double]$entry.A.hp -ne 600 -or
        [double]$entry.A.maxHp -ne 600 -or [double]$entry.A.xp -ne 0 -or
        $entry.A.streak -ne "0" -or $entry.A.bounty -ne "70" -or
        $entry.A.entry -ceq $Step7.checkpoint.A.entry -or $entry.B.voyage -cne $Step7.checkpoint.B.voyage -or
        $entry.B.entry -cne $Step7.checkpoint.B.entry -or $entry.PC.voyage -cne $Step7.checkpoint.B.voyage -or
        $entry.B.balance -ne "50" -or $entry.replay.reason -cne "stale_entry") {
      throw "$Name 第八步离场重进回执不符"
    }
  } elseif ($Name -eq "Rejoin") {
    $beforeStep = $data.before_leave
    $saved = $data.saved
    if ($beforeStep.watch.voyage -cne $last.voyage -or $beforeStep.watch.own -ne "true" -or
        $beforeStep.A.entry -cne $last.entry -or $beforeStep.A.voyage -cne $last.voyage -or
        $beforeStep.B.balance -ne "50" -or [double]$beforeStep.B.hp -ne 500 -or $beforeStep.B.hull -ne "true" -or
        $saved.old.entry -cne $last.entry -or $saved.old.voyage -cne $last.voyage -or
        $saved.inputPacket.entry -cne $last.entry -or $saved.inputPacket.voyage -cne $last.voyage -or
        [int64]$saved.inputPacket.seq -lt 1 -or [int64]$saved.inputPacket.seq -gt [int64]$saved.old.controlSeq -or
        $saved.old.weaponEntry -cne $last.entry -or $saved.old.weaponVoyage -cne $last.voyage -or
        $last.operations.Split(",") -cnotcontains $saved.old.op -or
        $Step7.checkpoint.A.operations.Split(",") -cnotcontains $saved.old.op -or
        $saved.old.controlSeq -notmatch '^\d+$' -or [int64]$saved.old.controlSeq -lt 1) {
      throw "Rejoin 离场前旧信息与真实包记录不符"
    }
    foreach ($role in "A", "B") {
      foreach ($field in "level", "growthXpQuarters", "skills", "choices", "owned", "ammo", "balance",
          "diamonds", "autoOwned", "autoEnabled", "history", "lastDeath", "incoming", "outgoing") {
        $value = $Step7[$role][$field]
        if ($null -eq $value -or $value -cne $saved.profiles[$role][$field]) {
          throw "Rejoin 离场前两档与第七步 $role.$field 不符"
        }
      }
    }
  }
  if ($Name -eq "Rejoin") { return }
  $expected = if ($Name -eq "Before") { 105 } else { 70 }
  $frozen, $alive = $data.frozen, $data.revived
  if (-not $frozen.A.death -or $frozen.B.incoming -cne "$($frozen.A.death)/credited/$expected/300" -or
      $alive.profiles.B.incoming -cne $frozen.B.incoming -or $alive.profiles.A.lastDeath -cne $frozen.A.death -or
      [math]::Abs([double]$frozen.A.reviveAt - [double]$frozen.at - 20) -gt 0.001 -or
      $alive.revival.death -cne $frozen.A.death -or $alive.revival.paused -ne "false" -or
      [math]::Abs([double]$alive.revival.deadline - [double]$frozen.A.reviveAt) -gt 0.01 -or
      [double]$alive.A.spawned -lt [double]$frozen.A.reviveAt -or $alive.A.level -ne "1" -or $alive.A.ammo -ne "2" -or
      $frozen.A.frozen -ne "$expected" -or $frozen.A.death -cne $alive.A.lastDeath -or
      $alive.profiles.B.balance -ne [string](50 + $expected) -or [double]$alive.profiles.B.xp -ne 75 -or
      $alive.A.balance -ne "320" -or $alive.A.skills -ne "10" -or $alive.A.removed -ne "19" -or
      [double]$alive.A.reload -ne 6 -or [double]$alive.A.hp -ne 500 -or $alive.A.route -ne "normal") {
    throw "$Name 反杀与复活实测不符 $($frozen.A.death)"
  }
}

function Confirm-M1Steps([string]$Name, $Summary) {
  if ($Name -in "Shop","Mutual","Leave","Aim","Join","Rewards" -or $Name -like "Skill*") {
    if (-not $Summary.c3.sailing.Count) { throw "$Name 缺少实际操船记录" }
  }
  $actual = @($Summary.c3.steps | ForEach-Object { $_.name })
  $required = $cases[$Name].steps
  if ($required -and ($actual -join " ") -cne $required) {
    throw "$Name 步骤缺失或顺序不符，收到 $actual"
  }
  $shots = @()
  $requiredShots = $cases[$Name].screenshots -split " "
  foreach ($step in $Summary.c3.steps) {
    if ($step.session -cne $Summary.play_session -or -not $step.data.Count) {
      throw "$Name 步骤 $($step.name) 缺回执或会话不符"
    }
    if ($step.name -eq "manual_auto_same_step") { Confirm-C3CombinedHits $step.data }
    if ($step.name -in "kill_1", "kill_2", "shop_replay_paused", "revived") {
      $wait = $step.data.revival
      $death = if ($step.name -eq "revived") { $step.data.A.lastDeath } else { $step.data.deathId }
      if (-not $death -or $wait.death -cne $death -or $wait.paused -ne [string]($step.name -eq "shop_replay_paused") -or
          $wait.kind -cne "revival" -or $wait.run -cne $Summary.runtime.server.run -or
          $wait.scope -cne $Summary.runtime.server.scope -or [double]$wait.skipped -lt 0 -or
          [double]$wait.skipped -gt 20 -or [double]$wait.reached -lt [double]$wait.deadline - 1.01 -or
          [double]$wait.reached -lt [double]$wait.started + [double]$wait.skipped - 0.01) {
        throw "$Name 复活计时回执无效 $($step.name)"
      }
    }
    if (($step.name -like "chest_*" -and [int]$step.data.batch -gt 1) -or $step.name -eq "join_batch_two") {
      $wait = $step.data.refresh
      if (-not $wait -or $wait.kind -cne "chest" -or $wait.run -cne $Summary.runtime.server.run -or
          $wait.scope -cne $Summary.runtime.server.scope -or [int]$wait.batch + 1 -ne [int]$step.data.batch -or
          [double]$wait.skipped -lt 0 -or [double]$wait.skipped -gt 180 -or
          [double]$wait.reached -lt [double]$wait.started + [double]$wait.skipped - 0.01 -or
          [math]::Abs([double]$wait.activeFrom - [double]$wait.claimedAt - 180) -gt 0.01 -or
          [math]::Abs([double]$wait.deadline - [double]$wait.claimedAt - 180) -gt 0.01) {
        throw "$Name 缺少 $($step.name) 的 180 秒等待与刷新回执"
      }
    }
    if ($step.name -cin $requiredShots -and -not $step.screenshot) { throw "$Name 缺少 $($step.name) 截图" }
    if ($step.screenshot) {
      if ($step.screenshot -cne "c3_$($step.name).png" -or -not $Summary.captures[$step.screenshot]) {
        throw "$Name 步骤 $($step.name) 缺截图"
      }
      $shots += $step.screenshot
    }
  }
  if (($shots -join ",") -cne ($Summary.c3.screenshots -join ",")) { throw "$Name 步骤与截图索引不符" }
  $expected = @("m0_smoke.png")
  if ($Summary.first_skill.tapped) { $expected += "first_skill.png" }
  if ($Name -eq "Duel") {
    if ($Summary.duel.clientRun -cne $Summary.runtime.client.run -or
        $Summary.duel.serverRun -cne $Summary.runtime.server.run) { throw "双船交火运行编号不符" }
    $expected += @("harbor.png", "held.png", "aiming.png", "gate.png", "ready.png", "salvo.png",
      "reload.png", "incoming.png", "torpedo.png", "damage.png", "sprint.png", "late.png", "cleanup.png")
  }
  if ($cases[$Name].ending) {
    $expected += "contest_approach.png", "contest_salvo.png"
    if ($cases[$Name].side -eq "A") { $expected += "contest_shop.png", "contest_choice.png" }
    else { $expected += "contest_b_sunk.png" }
  }
  if ($Name -eq "Voyage") { $expected += "voyage_checkpoint_0.png", "voyage_shore.png" }
  foreach ($file in $expected) {
    if (-not $Summary.captures[$file]) { throw "$Name 缺关键截图 $file" }
  }
}

function Confirm-M1Run([string]$Name, $Row) {
  $dir = Join-Path $OutDir $Row.folder
  $summary = Read-M1Json (Join-Path $dir "summary.json")
  $trace = Read-M1Json (Join-Path $dir "closed-trace.json")
  $session = $summary.play_session
  $run = $summary.runtime
  if (-not $session -or $session -cne $Row.session -or $summary.map_id -cne $suite.map -or
      $summary.git_head -cne $suite.head -or $summary.mode -cne "SE Studio PC" -or
      $summary.c3.scenario -cne $Name -or $summary.phase -cne "complete" -or
      $summary.error -or $summary.cleanup_error -or $summary.c3.cleanupError -or
      $summary.entry_voyage_match -ne $true -or $summary.all_passed -ne $true -or $summary.c3.passed -ne $true -or
      $summary.logs.play_session -cne $session -or $summary.started_play -ne $true -or $summary.editor_state -cne "idle" -or
      $trace.playSession -cne $session -or $trace.freshness.playSession -cne $session -or
      $trace.freshness.status -cne "FRESH_COMPLETE" -or $trace.summary.errorCount -ne 0 -or
      $trace.summary.warningCount -ne 0 -or $summary.exitCheck.dirty -ne $false -or
      $Row.deploy.editor_verified -ne $true -or $Row.deploy.map -cne $suite.map) {
    throw "$Name 缺完整会话、通过断言或正常退出回执，阶段 $($summary.phase) $($summary.error)"
  }
  $metrics = $summary.metrics
  if ($metrics.play_session -cne $session -or $metrics.run -cne $run.client.run -or
      $metrics.scenario -cne $Name -or $metrics.clock -cne "Heartbeat" -or
      $metrics.duration_clock -cne "World.GetServerTime" -or $metrics.duration_s -le 0 -or
      $metrics.sample_count -le 0 -or $metrics.frame_time_s -le 0 -or
      $metrics.avg_fps -le 0 -or $metrics.low1_fps -le 0 -or
      $metrics.editor_pid -le 0 -or $metrics.private_start_bytes -le 0 -or $metrics.private_end_bytes -le 0 -or
      -not $metrics.memory_scope -or -not $metrics.render_source -or
      ($metrics.render_samples -gt 0 -and $metrics.render_fps_avg -le 0) -or
      ($metrics.render_samples -eq 0 -and $metrics.missing_fields -notcontains "render_fps_avg")) {
    throw "$Name 缺少本局帧、时长或编辑器内存样本"
  }
  foreach ($check in $summary.preflight, $summary.exitCheck) {
    if ($check.passed -ne $true -or $check.projectID -cne $suite.map -or $check.codeDiff.differs -ne 0 -or
        $check.codeDiff.'only-on-map' -ne 0 -or $check.codeDiff.'only-local' -ne 0) { throw "$Name 地图或代码差异异常" }
  }
  $log = Get-Content -LiteralPath (Join-Path $dir "play.log") -Raw
  foreach ($side in "server", "client") {
    $banner = $run[$side]
    if ($banner.run -cne $Row[$side] -or $banner.build -cne $suite.build -or $banner.protocol -ne $suite.protocol -or
        -not $log.Contains("build=$($suite.build) proto=$($suite.protocol) side=$side ") -or
        -not $log.Contains("run=$($banner.run)")) { throw "$Name 的 $side 运行编号、构建或日志不匹配" }
  }
  if ($Row.scope -cne $run.server.scope -or -not $log.Contains("scope=$($Row.scope) ")) { throw "$Name 隔离域不符" }
  Confirm-M1Scope $Name $Row $summary
  if ($cases[$Name].ending) { Confirm-M1Story $Name $summary (Read-M1Json (Join-Path $dir "step7.json")) }
  if (($Name -eq "Duel" -and ($summary.duel.passed -ne $true -or -not $summary.duel.samples.cleanup)) -or
      ($Name -eq "Legacy" -and ($summary.growth.passed -ne $true -or -not $summary.growth.M1_PROFILE_PROBE)) -or
      ($Name -eq "Voyage" -and ($summary.voyage.passed -ne $true -or $summary.voyage.samples.Count -ne 20)) -or
      ($cases[$Name].script -and (-not $summary.c3.steps.Count -or -not $summary.c3.screenshots.Count))) {
    throw "$Name 缺场景检查点"
  }
  Confirm-M1Steps $Name $summary
  if (($Row.screenshots -join ",") -cne ($summary.captures.Keys -join ",")) { throw "$Name 场景截图索引不符" }
  if (-not $summary.captures["m0_smoke.png"] -or $summary.screenshot.reason_code -ne "FRAME_VALID") {
    throw "$Name 首帧无效"
  }
  foreach ($file in $summary.captures.Keys) {
    $path = Join-Path $dir $file
    if ($file -cnotmatch '^[\w.-]+\.png$' -or (Get-FileHash -LiteralPath $path).Hash -cne $summary.captures[$file]) {
      throw "$Name 截图缺失或内容变化 $file"
    }
  }
  $files = @("summary.json", "closed-trace.json", "play.log")
  if ($cases[$Name].ending) { $files += "step7.json" }
  foreach ($file in $files) {
    if ((Get-FileHash -LiteralPath (Join-Path $dir $file)).Hash -cne $Row.hashes[$file]) {
      throw "$Name 回执内容变化 $file"
    }
  }
}
