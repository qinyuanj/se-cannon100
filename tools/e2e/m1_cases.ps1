. "$PSScriptRoot/gm_wait.ps1"

function Get-M1Cases {
  return [ordered]@{
    Duel = @{}
    Rejoin = @{
      screenshots = "before_leave"
      side = "A"; ending = "Rejoin"; script = "m1_counter.ps1"
      steps = "before_leave saved"
    }
    Handoff = @{
      screenshots = "handoff"
      previous = "Rejoin"; script = "m1_counter.ps1"; invoke = "Confirm-C3Handoff"
      steps = "handoff"
    }
    Before = @{
      screenshots = "counter_start counter_1 counter_2 counter_3 frozen revived"
      side = "A"; ending = "Before"; script = "m1_counter.ps1"
      steps = "counter_start counter_1 counter_2 counter_3 frozen revived"
    }
    After = @{
      screenshots = "watch rejoin counter_start counter_1 counter_2 counter_3 counter_4 frozen revived"
      side = "B"; ending = "After"; script = "m1_counter.ps1"
      steps = "watch release rejoin counter_start counter_1 counter_2 counter_3 counter_4 frozen " +
        "revived"
    }
    Shop = @{
      screenshots = "shop_dead shop_replay_paused shop_revived shop_switch_in_flight"
      script = "m1_special.ps1"; invoke = "Invoke-C3Special"
      steps = "shop_dead shop_replay_paused shop_revived shop_switch_in_flight"
    }
    ShopBack = @{
      screenshots = "shop_back_checkout"
      previous = "Shop"; script = "m1_special.ps1"; invoke = "Invoke-C3Special"
      steps = "shop_back_checkout"
    }
    Mutual = @{
      screenshots = "mutual_ready mutual_sunk mutual_revived"
      script = "m1_special.ps1"; invoke = "Invoke-C3Special"
      steps = "mutual_ready mutual_sunk mutual_breakpoints mutual_revived mutual_replay"
    }
    Leave = @{
      screenshots = "leave_ready leave_cleanup leave_settled"
      script = "m1_special.ps1"; invoke = "Invoke-C3Special"
      steps = "leave_ready leave_cleanup leave_settled"
    }
    Join = @{
      screenshots = "join_first_area join_salvo_entry join_batch_two"
      settle = 12; script = "m1_special.ps1"; invoke = "Invoke-C3Special"
      steps = "join_first_area join_salvo_entry join_batch_two"
    }
    Skill1 = @{
      screenshots = "ram_hit torpedo_skill2"
      skill = 1; second = 2; script = "m1_skills.ps1"; invoke = "Invoke-C3Skills"
      steps = "ready ram_hit kill_1 kill_2 choice_2 learned_2 torpedo_skill2"
    }
    Skill6 = @{
      screenshots = "torpedo_skill6"
      skill = 1; second = 6; script = "m1_skills.ps1"; invoke = "Invoke-C3Skills"
      steps = "ready kill_1 kill_2 choice_6 learned_6 torpedo_skill6 torpedo_reloaded_6"
    }
    Skill10 = @{
      screenshots = "repair_skill10"
      skill = 10; script = "m1_skills.ps1"; invoke = "Invoke-C3Skills"
      steps = "ready repair_skill10"
    }
    Skill11 = @{
      screenshots = "repair_skill11"
      skill = 10; second = 11; script = "m1_skills.ps1"; invoke = "Invoke-C3Skills"
      steps = "ready kill_1 kill_2 choice_11 learned_11 repair_skill11"
    }
    Skill15 = @{
      screenshots = "repair_skill15"
      skill = 10; second = 15; script = "m1_skills.ps1"; invoke = "Invoke-C3Skills"
      steps = "ready kill_1 kill_2 choice_15 learned_15 repair_skill15"
    }
    Skill19 = @{
      screenshots = "cannon_skill19"
      skill = 1; second = 19; script = "m1_skills.ps1"; invoke = "Invoke-C3Skills"
      steps = "ready kill_1 kill_2 choice_19 learned_19 cannon_skill19 cannon_reloaded_19 " +
        "chest_skill19_xp1_row9 chest_skill19_xp2_row9 xp_level2_two_quarters"
    }
    Skill23 = @{
      screenshots = "reinforcement_23 reinforcement_24"
      skill = 23; second = 24; script = "m1_skills.ps1"; invoke = "Invoke-C3Skills"
      steps = "ready reinforcement_23 kill_1 kill_2 choice_24 learned_24 reinforcement_24"
    }
    Rewards = @{
      screenshots = "bottle_row16_storm bottle_row18_seal"
      script = "m1_skills.ps1"; invoke = "Invoke-C3Skills"
      steps = "ready start bottle_row11 bottle_row12 bottle_row15 bottle_row16_storm " +
        "bottle_row14 bottle_row13 bottle_row17 bottle_row18_seal " +
        "chest_row2 chest_row3 chest_row4 chest_row5 chest_row6 chest_row7 " +
        "chest_row8 chest_row9 chest_row10 chests_done rewards_final"
    }
    Aim = @{
      screenshots = "unowned_rejected permanent_unlock auto_torpedo_40m manual_auto_same_step diamond_100_replay"
      script = "m1_samples.ps1"; invoke = "Invoke-C3Samples"
      steps = "preflight fresh_domain unowned_rejected permanent_unlock toggle_off_preserved " +
        "auto_torpedo_40m manual_auto_same_step next_auto_cannon diamond_100_replay"
    }
    AimBack = @{
      screenshots = "back_restored reconcile_pending back_toggle_on reentry_ledger_replay"
      previous = "Aim"; script = "m1_samples.ps1"; invoke = "Invoke-C3Samples"
      steps = "preflight back_restored reconcile_pending reconcile_released back_toggle_on " +
        "reentry_ledger_replay"
    }
    Gems = @{
      screenshots = "gems_limit_and_replay"
      script = "m1_samples.ps1"; invoke = "Invoke-C3Samples"
      steps = "preflight gems_fresh_domain gems_limit_and_replay"
    }
    Legacy = @{}
    Voyage = @{}
    VoyageBack = @{ previous = "Voyage" }
    Default = @{}
  }
}

function Confirm-M1Runtime {
  $report.mode = "SE Studio PC"
  $report.runtime = [ordered]@{}
  foreach ($side in "server", "client") {
    $source = @"
local m = require('$side.main')
local b = m.runtime.banner
local scope = m.profileBridge and m.profileBridge.isolation.testScope or '-'
return string.format("M1_RUN side=%s build=%s protocol=%s run=%s scope=%s", b.side, b.buildTag,
  b.protocolVersion, b.runId, scope)
"@
    $banner = Read-ProbeFields (Invoke-DuelCode $side $source) "M1_RUN"
    if ($banner.side -cne $side -or -not $banner.run -or -not $banner.build -or -not $banner.protocol) {
      throw "$side 缺运行编号、构建或协议"
    }
    $report.runtime[$side] = $banner
  }
  $server = $report.runtime.server
  $client = $report.runtime.client
  if ($server.scope -cne $TestScope -or $server.build -cne $client.build -or $server.protocol -ne $client.protocol) {
    throw "隔离域应为 $TestScope，双端实测 $($report.runtime | ConvertTo-Json -Compress)"
  }
  Save-Report
}

function Save-C3Step([string]$Name, $Data) {
  $report.phase = "c3_$Name"
  $state = Get-EditorStatus
  if (-not $state.in_game_runtime -or $state.play_session -cne $report.play_session -or $state.map_id -cne $report.map_id) {
    throw "$Name 会话或地图已切换，当前会话 $($state.play_session)"
  }
  $step = [ordered]@{ name = $Name; session = $report.play_session; data = $Data }
  $report.c3.steps += $step
  Save-Report
  if ($Name -cin ($case.screenshots -split " ")) {
    $shot = Capture-ValidShot "c3_$Name.png"
    if (-not $shot.valid) { throw "$Name 截图无效" }
    $step.screenshot = $shot.file
    $report.c3.screenshots += $shot.file
    Save-Report
  }
  Write-Host "[M1-C] $Scenario $Name"
}

function Save-M1Log([string]$LogPath) {
  $session = $report.play_session
  # 满阶压测的逐帧记录加上服务端采样会超过 CLI 缺省的 1 MiB。
  $maxLogBytes = if ($FullTier) { 4MB } else { 1MB }
  $log = (Invoke-CliJson @("log", "latest", "--play-session", $session, "--log-path", $LogPath,
    "--max-bytes", "$maxLogBytes")).Data
  if ($log.freshness.status -cne "FRESH_COMPLETE" -or $log.playSession -cne $session -or $log.truncated) {
    throw "会话 $session 的双端日志不完整"
  }
  $log.rawText | Set-Content -LiteralPath (Join-Path $OutDir "play.log") -Encoding utf8NoBOM
  foreach ($side in "server", "client") {
    $banner = $report.runtime[$side]
    $tag = "build=$($banner.build) proto=$($banner.protocol) side=$side "
    $lines = @($log.rawText -split "\r?\n" | Where-Object { $_.Contains($tag) })
    if ($lines.Count -ne 1 -or -not $lines[0].Contains("run=$($banner.run)")) {
      throw "$side 启动日志与游戏运行编号不一致 $lines"
    }
  }
}

function Skip-C3Wait([string]$Kind) {
  $wait = Read-ProbeFields (Invoke-GmWait $Kind) GM_WAIT
  if ($wait.run -cne $report.runtime.server.run -or $wait.scope -cne $TestScope -or
      $wait.kind -cne $Kind -or [double]$wait.skipped -lt 0 -or [double]$wait.offset -lt [double]$wait.skipped - 0.000001 -or
      [double]$wait.reached -lt [double]$wait.started + [double]$wait.skipped - 0.01) {
    throw "快进时钟与本局不符 $($wait | ConvertTo-Json -Compress)"
  }
  Write-Host "[M1] $Kind 双端跳过 $($wait.skipped) 秒"
  return $wait
}

function Confirm-C3CombinedHits($Data) {
  $hp = [double]$Data.hpBefore
  $seen = @{}
  $cannonHits = 0
  foreach ($impact in $Data.impacts) {
    $key = "$($impact.salvo)/$($impact.index)"
    if ($seen[$key]) { throw "同帧射击重复结算 $key" }
    $seen[$key] = $true
    if ($impact.salvo -ceq $Data.manualSalvo -and $impact.index -in "1","2","3") {
      if ($impact.target -ceq "nil" -and $impact.hp -ceq "nil" -and [double]$impact.radius -eq 0) { continue }
      $cannonHits++
      $hp -= 40
    } elseif ($impact.salvo -ceq $Data.autoSalvo -and $impact.index -ceq "1") {
      $hp -= 100
    } else {
      throw "同帧射击收到意外弹号 $key"
    }
    if ($impact.target -cne $Data.voyage -or [double]$impact.hp -ne $hp) {
      throw "同帧射击 $key 应命中 $($Data.voyage) 并剩 $hp，实际 $($impact.target) 剩 $($impact.hp)"
    }
  }
  if ($seen.Count -ne 4 -or $cannonHits -lt 1 -or $hp -ne [double]$Data.botHp) {
    throw "火炮和鱼雷须各有命中，四发逐项结算应与实船生命一致 $($Data | ConvertTo-Json -Depth 4 -Compress)"
  }
}

function Skip-C3ChestWait([int]$Batch, [double]$ClaimedAt) {
  $wait = Skip-C3Wait chest
  if ([int]$wait.batch -ne $Batch -or [math]::Abs([double]$wait.deadline - $ClaimedAt - 180) -gt 0.01 -or
      [double]$wait.reached -lt [double]$wait.deadline - 0.01) {
    throw "第 $Batch 批刷新截止或时钟不符"
  }
  $wait.claimedAt = $ClaimedAt
  return $wait
}

function Skip-C3RevivalWait([string]$DeathId, [bool]$Paused = $false) {
  $wait = Skip-C3Wait revival
  if ($wait.death -cne $DeathId -or $wait.paused -ne [string]$Paused -or
      [double]$wait.reached -lt [double]$wait.deadline - 1.01) {
    throw "复活时钟或暂停状态不符 $DeathId"
  }
  return $wait
}
