function ConvertTo-C3Number([string]$Value) {
  if ([string]::IsNullOrWhiteSpace($Value) -or $Value -eq "nil") { return [double]::NaN }
  return [double]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture)
}

function Assert-C3([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw "C3 断言失败：$Message" }
}

function Assert-C3Close([string]$Actual, [double]$Expected, [double]$Tolerance, [string]$Message) {
  $number = ConvertTo-C3Number $Actual
  if ([double]::IsNaN($number) -or [math]::Abs($number - $Expected) -gt $Tolerance) {
    throw "C3 断言失败：$Message 预期 $Expected ± $Tolerance，实际 $Actual"
  }
}

function Assert-C3Csv([string]$Actual, [string[]]$Expected, [string]$Message) {
  $left = @($Actual -split "," | Where-Object { $_ -ne "none" -and $_ -ne "" })
  $right = @($Expected | Where-Object { $_ -ne "" })
  $same = $left.Count -eq $right.Count
  if ($same) {
    for ($index = 0; $index -lt $left.Count; $index++) {
      if ($left[$index] -cne $right[$index]) { $same = $false; break }
    }
  }
  if (-not $same) { throw "C3 断言失败：$Message 预期 $($right -join ',')，实际 $Actual" }
}

function Get-C3State([string]$Side = "A") {
  $line = Invoke-DuelCode server "return require('server.main').c3SkillProbe.read('$Side')"
  $state = Read-ProbeFields $line "C3_SKILL"
  $expectedEntry = if ($Side -eq "B") { $script:c3EntryB } else { $serverEntry }
  if ($state.run -cne $report.runtime.server.run -or ($expectedEntry -and $state.entry -cne $expectedEntry)) {
    throw "C3 运行或主档已切换 $line"
  }
  return $state
}

function Get-C3Client {
  $line = Invoke-DuelCode client "return require('client.main').c3SkillProbe.read()"
  $state = Read-ProbeFields $line "C3_SKILL"
  if ($state.run -cne $report.runtime.client.run -or $state.entry -cne $serverEntry) {
    throw "C3 客户端快照不是本次 PC $line"
  }
  return $state
}

function Wait-C3Condition([scriptblock]$Check, [string]$Label, [int]$Seconds = 15) {
  $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
  $last = "尚无回执"
  do {
    try {
      $sample = & $Check
      if ($sample) { return $sample }
    } catch {
      $last = $_.Exception.Message
    }
    Start-Sleep -Milliseconds 180
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "C3 等待超时：$Label；实际 $last"
}

function Test-C3ValueEqual([string]$Actual, [string]$Expected) {
  if ($Actual -ceq $Expected) { return $true }
  if ($Expected -notmatch '^-?\d+(?:\.\d+)?$' -or $Actual -notmatch '^-?\d+(?:\.\d+)?$') { return $false }
  return (ConvertTo-C3Number $Actual) -eq (ConvertTo-C3Number $Expected)
}

function Wait-C3State($Expected, [string]$Side = "A", [int]$Seconds = 15) {
  return Wait-C3Condition {
    $actual = Get-C3State $Side
    foreach ($name in $Expected.Keys) {
      if (-not (Test-C3ValueEqual $actual[$name] ([string]$Expected[$name]))) { throw "$name=$($actual[$name])" }
    }
    return $actual
  } "服务端 $Side $(($Expected.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')" $Seconds
}

function Wait-C3Client($Expected, [int]$Seconds = 12) {
  return Wait-C3Condition {
    $actual = Get-C3Client
    foreach ($name in $Expected.Keys) {
      if (-not (Test-C3ValueEqual $actual[$name] ([string]$Expected[$name]))) { throw "$name=$($actual[$name])" }
    }
    return $actual
  } "客户端 $(($Expected.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')" $Seconds
}

function Send-C3Tap([string]$Point) {
  if ($Point -notmatch '^(-?\d+),(-?\d+)$') { throw "C3 缺少可点按像素坐标，实际 $Point" }
  $res = Invoke-CliJson @("input", "touch", $Matches[1], $Matches[2], "--phase", "tap")
  if (-not $res.Data.success) { throw "C3 点按 $Point 失败 $($res.Raw)" }
}

function Test-C3Heading([string]$Value, [double]$Expected) {
  $number = ConvertTo-C3Number $Value
  if ([double]::IsNaN($number)) { return $false }
  $delta = [math]::Abs(($number - $Expected) % 360)
  if ($delta -gt 180) { $delta = 360 - $delta }
  return $delta -le 4
}

function Move-C3Pair([double]$AX, [double]$AZ, [double]$AH, [double]$BX, [double]$BZ, [double]$BH) {
  Move-C3Ship B $BX $BZ $BH
  Move-C3Ship A $AX $AZ $AH
  return Wait-C3Condition {
    $a = Get-C3State "A"
    $b = Get-C3State "B"
    if ($a.present -ne "true" -or $b.present -ne "true") { return $null }
    if ([math]::Abs((ConvertTo-C3Number $a.x) - $AX) -gt 2 -or
        [math]::Abs((ConvertTo-C3Number $a.z) - $AZ) -gt 2 -or
        [math]::Abs((ConvertTo-C3Number $b.x) - $BX) -gt 2 -or
        [math]::Abs((ConvertTo-C3Number $b.z) - $BZ) -gt 2) { return $null }
    if (-not (Test-C3Heading $a.heading $AH) -or -not (Test-C3Heading $b.heading $BH)) { return $null }
    return @{ A = $a; B = $b }
  } "正式航行就位 A=$AX,$AZ($AH) B=$BX,$BZ($BH)" 10
}

function Get-C3Receipts([ValidateSet("cannon", "torpedo", "repair", "sprint")][string]$Kind) {
  $raw = Invoke-DuelCode server "return require('server.main').c3SkillProbe.receipts('$Kind')"
  $items = @()
  foreach ($line in ($raw -split "\r?\n")) {
    if ($line.StartsWith("C3_RECEIPT ")) { $items += Read-ProbeFields $line "C3_RECEIPT" }
  }
  return $items
}

function Wait-C3NewReceipt([string]$Kind, [int]$AfterCount, [int]$Seconds = 6) {
  return Wait-C3Condition {
    $items = @(Get-C3Receipts $Kind)
    if ($items.Count -gt $AfterCount) { return $items[-1] }
    return $null
  } "服务端 $Kind 新回执，已有 $AfterCount 条" $Seconds
}

function Invoke-C3Ram {
  $pair = Move-C3Pair 120 60 270 108 60 270
  Assert-C3 ([double]$pair.A.hp -eq 500 -and [double]$pair.B.hp -eq 500 -and $pair.A.skills -eq "1") "撞角前双船或技能不符"
  Send-ShipInput W 820
  $a = Wait-C3State @{ hp = 350; ramCooldown = 2; ramDamage = 200; ramSelfDamage = 150 } A 5
  $b = Wait-C3State @{ hp = 300 } B 5
  $ui = Wait-C3Client @{ hp = 350; maxHp = 500; hudHp = 350 } 4
  $gap = [math]::Sqrt([math]::Pow([double]$a.x - [double]$b.x, 2) + [math]::Pow([double]$a.z - [double]$b.z, 2))
  Assert-C3Close $gap 5 0.05 "撞击时双船中心距"
  Assert-C3 ([double]$a.ramRemain -gt 0 -and [double]$a.ramRemain -le 2) "撞击没有进入冷却 $($a.ramRemain)"
  Save-C3Step "ram_hit" ([ordered]@{
    skill = 1; hp = $a.hp; maxHp = $a.maxHp; targetHp = $b.hp; gap = $gap
    targetDamage = [double]$pair.B.hp - [double]$b.hp; selfDamage = [double]$pair.A.hp - [double]$a.hp
    cooldown = $a.ramCooldown; remaining = $a.ramRemain; hudHp = $ui.hudHp
  })
}

function Wait-C3BotRestored([int]$Seconds = 25) {
  return Wait-C3Condition {
    $b = Get-C3State "B"
    if ($b.dead -ne "false" -or $b.hull -ne "true" -or
        (ConvertTo-C3Number $b.shieldRemain) -gt 0.05) { return $null }
    return $b
  } "机器人正常复活、船体回场且复活护盾结束" $Seconds
}

function Invoke-C3TorpedoDamageA([double]$TargetHp = 300) {
  Wait-C3BotRestored 35 | Out-Null
  Move-C3Pair 60 -30 270 35 -30 90 | Out-Null
  for ($shot = 0; $shot -lt 6; $shot++) {
    $ready = Wait-C3Condition {
      $a = Get-C3State "A"
      $b = Get-C3State "B"
      if ($a.dead -ne "false" -or $b.dead -ne "false" -or $b.hull -ne "true") { return $null }
      if ([double]$a.shieldRemain -gt 0.05 -or [double]$b.torpedoRemain -gt 0.05) { return $null }
      return @{ A = $a; B = $b }
    } "乙鱼雷击伤甲前双船存活、甲无护盾且乙鱼雷装填完成" 25
    if ([double]$ready.A.hp -le $TargetHp) { return $ready.A }
    $hpBeforeShot = [double]$ready.A.hp
    $ax = ([double]$ready.A.x).ToString("F3", [Globalization.CultureInfo]::InvariantCulture)
    $az = ([double]$ready.A.z).ToString("F3", [Globalization.CultureInfo]::InvariantCulture)
    $raw = Invoke-DuelCode server "return require('server.main').c3SkillProbe.bot_fire_at('torpedo',$ax,$az)"
    $fired = Read-ProbeFields $raw "C3_BOT_FIRE"
    Assert-C3 ($fired.accepted -eq "true") "乙实射鱼雷击伤甲未受理 $raw"
    $hurt = Wait-C3Condition {
      $sample = Get-C3State "A"
      if ([double]$sample.hp -ge $hpBeforeShot - 1) { return $null }
      return $sample
    } "乙鱼雷真实命中甲（发射前 HP $hpBeforeShot）" 8
    Assert-C3Close $hurt.hp ($hpBeforeShot - 100) 0.001 "乙单发鱼雷真实伤害"
  }
  throw "乙鱼雷击伤甲未降到目标生命 $TargetHp，实际 $((Get-C3State 'A').hp)"
}

function Invoke-C3KillBotForXp([int]$Ordinal) {
  Move-C3Pair 120 60 270 95 60 90 | Out-Null
  $ready = Wait-C3Condition {
    $a = Get-C3State "A"
    $b = Get-C3State "B"
    if ($a.dead -ne "false" -or $b.dead -ne "false" -or $b.hull -ne "true" -or $b.maxHp -ne "500") { return $null }
    if ([double]$b.shieldRemain -gt 0.05 -or [double]$a.cannonRemain -gt 0.05 -or [double]$a.torpedoRemain -gt 0.05) { return $null }
    return @{ A = $a; B = $b }
  } "第 $Ordinal 次击杀前双方就位、目标无护盾且甲武器就绪" 15
  $hpBeforeShot = [double]$ready.B.hp
  $salvoDelta = $null
  $deadline = [DateTime]::UtcNow.AddSeconds(50)
  while ([DateTime]::UtcNow -lt $deadline) {
    $a = Get-C3State "A"
    $b = Get-C3State "B"
    if ($b.dead -eq "true" -or [double]$b.hp -le 0) { break }
    Assert-C3 ($a.dead -eq "false") "第 $Ordinal 次击沉乙前甲阵亡"
    $firedAny = $false
    if ([double]$a.cannonRemain -le 0.05 -and [double]$b.shieldRemain -le 0.05) {
      $beforeCount = @(Get-C3Receipts "cannon").Count
      Send-C3Tap $script:c3Buttons.cannon_px
      $receipt = Wait-C3NewReceipt "cannon" $beforeCount 6
      Assert-C3 ($receipt.accepted -eq "true") "第 $Ordinal 次击杀炮击未受理 $($receipt | ConvertTo-Json -Compress)"
      $salvoDelta = $receipt.cooldownDelta
      $firedAny = $true
    }
    $a = Get-C3State "A"
    $b = Get-C3State "B"
    if ($b.dead -eq "true" -and [double]$b.hp -le 0) { break }
    if ([double]$a.torpedoRemain -le 0.05 -and [double]$b.shieldRemain -le 0.05) {
      $torpBefore = @(Get-C3Receipts "torpedo").Count
      Send-C3Tap $script:c3Buttons.torpedo_px
      $torpReceipt = Wait-C3NewReceipt "torpedo" $torpBefore 6
      Assert-C3 ($torpReceipt.accepted -eq "true") "第 $Ordinal 次击杀鱼雷未受理 $($torpReceipt | ConvertTo-Json -Compress)"
      $firedAny = $true
    }
    Start-Sleep -Milliseconds $(if ($firedAny) { 250 } else { 350 })
  }
  $dead = Wait-C3State @{ dead = "true"; hp = "0" } "B" 15
  $a = Wait-C3Condition {
    $sample = Get-C3State "A"
    if ($sample.level -eq "1" -and $sample.xpQuarters -eq "200" -and
        (Test-C3ValueEqual $sample.xp "50") -and (Test-C3ValueEqual $sample.totalXp "50") -and
        (Test-C3ValueEqual $sample.dbXpQuarters "200") -and $Ordinal -eq 1) { return $sample }
    if ($sample.level -eq "2" -and $sample.xpQuarters -eq "0" -and $Ordinal -eq 2) { return $sample }
    return $null
  } "第 $Ordinal 次击杀后 PC 经验门槛不符，实际死亡 $($dead.death)" 10
  $revival = Skip-C3RevivalWait $dead.deathId
  Save-C3Step "kill_$Ordinal" ([ordered]@{
    deathId = $dead.deathId; revival = $revival
    ordinal = $Ordinal; ammo = "霰弹"; hpBeforeShot = $hpBeforeShot; targetHp = $dead.hp
    xp = $a.xp; xpQuarters = $a.xpQuarters; totalXp = $a.totalXp; level = $a.level
    dbXpQuarters = $a.dbXpQuarters; wallet = $a.dbBalance; salvoDelta = $salvoDelta
  })
  return $a
}

function Invoke-C3LearnSecond([int]$First, [int]$Target) {
  $prepared = Invoke-DuelCode server "return require('server.main').c3SkillProbe.prepare($First,$Target)"
  if ($prepared -notmatch "^C3_PREPARE first=$First target=$Target ") { throw "C3 发牌准备回执异常 $prepared" }
  Invoke-C3KillBotForXp 1 | Out-Null
  Wait-C3BotRestored 35 | Out-Null
  Invoke-C3KillBotForXp 2 | Out-Null
  $serverChoice = Wait-C3Condition {
    $a = Get-C3State "A"
    $ids = @($a.choices -split ",")
    if ($a.level -ne "2" -or $a.skills -cne "$First" -or $a.pendingChoices -ne "1" -or
        $ids -notcontains "$Target") { return $null }
    return $a
  } "升到 2 级后服务端候选应含 $Target" 8
  $clientChoice = Wait-C3Condition {
    $ui = Get-C3Client
    if ($ui.open -ne "true" -or $ui.pendingChoices -ne "1" -or $ui["skill${Target}_px"] -match "^none$|^$" -or
        -not $ui.ContainsKey("skill${Target}_px")) { return $null }
    return $ui
  } "客户端真实显示 $Target 可点按卡槽" 8
  Assert-C3Csv $clientChoice.choices @($serverChoice.choices -split ",") "双端候选一致"
  if ($Target -eq 24) {
    Assert-C3Close $serverChoice.hp 650 0.001 "舰体强化 10% 时升级加 100 当前生命"
    Assert-C3Close $serverChoice.maxHp 660 0.001 "2 级尚未学 24 的生命上限"
  }
  Save-C3Step "choice_$Target" ([ordered]@{
    offered = $serverChoice.choices; picked = $Target; level = $serverChoice.level
    hp = $serverChoice.hp; maxHp = $serverChoice.maxHp
    xp = $serverChoice.xp; wallet = $serverChoice.dbBalance; panelOpen = $clientChoice.open
    point = $clientChoice["skill${Target}_px"]
  })
  Send-C3Tap $clientChoice["skill${Target}_px"]
  $learned = Wait-C3State @{ level = "2"; skills = "$First,$Target"; pendingChoices = "0" } "A" 8
  $ui = Wait-C3Client @{ skills = "$First,$Target"; pendingChoices = "0"; open = "false" } 8
  Save-C3Step "learned_$Target" ([ordered]@{
    skills = $learned.skills; level = $learned.level; xp = $learned.xp; wallet = $learned.dbBalance
    choicesBefore = $clientChoice.choices; panelOpen = $ui.open
  })
  return $learned
}

function Invoke-C3TorpedoProbe([int]$Skill, [double]$ExpectedSpeed, [double]$ExpectedReload, [switch]$CheckGate) {
  $a = Wait-C3Condition {
    $sample = Get-C3State "A"
    $ui = Get-C3Client
    if ($sample.dead -ne "false" -or (ConvertTo-C3Number $sample.torpedoRemain) -gt 0.05 -or
        (ConvertTo-C3Number $ui.hudTorpedoCd) -gt 0.05) { return $null }
    return $sample
  } "鱼雷测试前 PC 存活且装填就绪" 15
  Assert-C3Close (Get-C3State "A").torpedoSpeed $ExpectedSpeed 0.001 "技能 $Skill 鱼雷速度"
  Assert-C3Close (Get-C3State "A").torpedoCooldownTotal $ExpectedReload 0.001 "技能 $Skill 鱼雷冷却配置"
  Move-C3Ship A 120 60 180
  $null = Wait-C3Condition {
    $a = Get-C3State "A"
    if ($a.dead -ne "false" -or -not (Test-C3Heading $a.heading 180) -or
        [double]$a.torpedoRemain -gt 0.05) { return $null }
    return $a
  } "鱼雷实射前 PC 已到 120,60 朝南且装填完成" 10
  Start-Sleep -Milliseconds 350
  $before = @(Get-C3Receipts "torpedo").Count
  Send-C3Tap $script:c3Buttons.torpedo_px
  $first = Wait-C3NewReceipt "torpedo" $before 6
  Assert-C3 ($first.accepted -eq "true" -and $first.kind -eq "torpedo" -and $first.salvo -ne "nil") "鱼雷实点未被受理 $($first | ConvertTo-Json -Compress)"
  Assert-C3Close $first.cooldownDelta $ExpectedReload 0.08 "技能 $Skill 鱼雷回执冷却"
  Assert-C3Close $first.readyDelta $ExpectedReload 0.001 "技能 $Skill 鱼雷发炮冷却"
  Assert-C3Close $first.speed $ExpectedSpeed 0.001 "技能 $Skill 真实出膛鱼雷速度"
  $travel = 60 / $ExpectedSpeed
  Assert-C3Close $first.duration $travel 0.002 "技能 $Skill 真实出膛航程时长"
  $live = Wait-C3Condition {
    $server = Get-C3State "A"
    $ui = Get-C3Client
    if ((ConvertTo-C3Number $server.activeTorpedoes) -lt 1 -or (ConvertTo-C3Number $server.torpedoRemain) -le 0) { return $null }
    return @{ Server = $server; Client = $ui }
  } "鱼雷真实入区并显示冷却" 3
  $data = [ordered]@{
    skill = $Skill; speed = $first.speed; duration = $first.duration; reload = $first.cooldownDelta
    salvo = $first.salvo; activeTorpedoes = $live.Server.activeTorpedoes
    hudTorpedoCd = $live.Client.hudTorpedoCd; clientProjectiles = $live.Client.projectiles
  }
  if ($CheckGate) {
    Start-Sleep -Milliseconds 220
    $denyBefore = @(Get-C3Receipts "torpedo").Count
    $feedbackBefore = [int]((Get-C3Client).feedbackCount)
    Send-C3Tap $script:c3Buttons.torpedo_px
    $deniedReceipt = Wait-C3NewReceipt "torpedo" $denyBefore 3
    Assert-C3 ($deniedReceipt.accepted -eq "false" -and $deniedReceipt.reason -eq "cooldown" -and
        $deniedReceipt.salvo -eq "nil") "冷却中第二次点按应由服务端拒绝且不出膛 $($deniedReceipt | ConvertTo-Json -Compress)"
    $denied = Wait-C3Condition {
      $ui = Get-C3Client
      if ([int]$ui.feedbackCount -le $feedbackBefore -or $ui.lastReason -ne "cooldown") { return $null }
      return $ui
    } "冷却中第二次点按产生新的 HUD cooldown 反馈" 3
    $during = @(Get-C3Receipts "torpedo")
    Assert-C3 ($during.Count -eq ($denyBefore + 1)) "冷却中只应多一条被拒回执且不含新鱼雷，实际 $($during.Count)"
    $data.cooldownDenied = $denied.lastReason
    $data.toast = $denied.toast
    $data.deniedAccepted = $deniedReceipt.accepted
    $data.deniedSalvo = $deniedReceipt.salvo
    $data.deniedReceiptSeq = $deniedReceipt.seq
  }
  Save-C3Step "torpedo_skill$Skill" $data
  $expired = Wait-C3Condition {
    $server = Get-C3State "A"
    if ((ConvertTo-C3Number $server.activeTorpedoes) -ne 0) { return $null }
    return $server
  } "鱼雷按实际航时完成行程并移出区域" 5
  Assert-C3Close $expired.activeTorpedoes 0 0.001 "鱼雷行程结束"
  if ($CheckGate) {
    $ready = Wait-C3Condition {
      $server = Get-C3State "A"
      $ui = Get-C3Client
      if ((ConvertTo-C3Number $server.torpedoRemain) -gt 0.05 -or
          (ConvertTo-C3Number $ui.hudTorpedoCd) -gt 0.05) { return $null }
      return $ui
    } "鱼雷冷却结束后 HUD 可再次开火" 15
    $count = @(Get-C3Receipts "torpedo").Count
    Send-C3Tap $script:c3Buttons.torpedo_px
    $second = Wait-C3NewReceipt "torpedo" $count 6
    Assert-C3 ($second.accepted -eq "true" -and $second.salvo -ne $first.salvo) "冷却结束后的第二枚鱼雷应实射成功 $($second | ConvertTo-Json -Compress)"
    Assert-C3Close $second.cooldownDelta $ExpectedReload 0.08 "第二枚鱼雷回执冷却"
    Save-C3Step "torpedo_reloaded_$Skill" ([ordered]@{
      first = $first.salvo; second = $second.salvo; waitReload = $first.cooldownDelta
      denied = $data.contains("cooldownDenied"); readyHud = $ready.hudTorpedoCd
    })
  }
}

function Invoke-C3CannonReloadProbe {
  $null = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Get-C3Client
    if ($a.dead -ne "false" -or (ConvertTo-C3Number $a.cannonRemain) -gt 0.05 -or
        (ConvertTo-C3Number $ui.hudCannonCd) -gt 0.05) { return $null }
    return $a
  } "火炮冷却验证前 PC 存活且装填就绪" 15
  Assert-C3Close (Get-C3State "A").cannonCooldownTotal 5 0.001 "技能 19 火炮冷却配置"
  Move-C3Ship A 120 60 180
  $null = Wait-C3Condition {
    $a = Get-C3State "A"
    if ($a.dead -ne "false" -or -not (Test-C3Heading $a.heading 180) -or
        [double]$a.cannonRemain -gt 0.05) { return $null }
    return $a
  } "火炮实射前 PC 已到 120,60 朝南且装填完成" 10
  Start-Sleep -Milliseconds 350
  $before = @(Get-C3Receipts "cannon").Count
  Send-C3Tap $script:c3Buttons.cannon_px
  $first = Wait-C3NewReceipt "cannon" $before 6
  Assert-C3 ($first.accepted -eq "true" -and $first.kind -eq "cannon") "技能 19 火炮实点未受理 $($first | ConvertTo-Json -Compress)"
  Assert-C3Close $first.cooldownDelta 5 0.08 "技能 19 火炮回执冷却"
  Assert-C3Close $first.readyDelta 5 0.001 "技能 19 火炮发炮冷却"
  $live = Wait-C3Condition {
    $server = Get-C3State "A"
    if ((ConvertTo-C3Number $server.cannonRemain) -le 0) { return $null }
    return $server
  } "火炮真实入区并进入 5 秒冷却" 3
  Start-Sleep -Milliseconds 220
  $denyBefore = @(Get-C3Receipts "cannon").Count
  $feedbackBefore = [int]((Get-C3Client).feedbackCount)
  Send-C3Tap $script:c3Buttons.cannon_px
  $deniedReceipt = Wait-C3NewReceipt "cannon" $denyBefore 3
  Assert-C3 ($deniedReceipt.accepted -eq "false" -and $deniedReceipt.reason -eq "cooldown" -and
      $deniedReceipt.salvo -eq "nil") "5 秒冷却中再次点炮应由服务端拒绝且不生成新齐射 $($deniedReceipt | ConvertTo-Json -Compress)"
  $denied = Wait-C3Condition {
    $ui = Get-C3Client
    if ([int]$ui.feedbackCount -le $feedbackBefore -or $ui.lastReason -ne "cooldown") { return $null }
    return $ui
  } "5 秒冷却中再次点炮产生新的 HUD cooldown 反馈" 3
  $during = @(Get-C3Receipts "cannon")
  Assert-C3 ($during.Count -eq ($denyBefore + 1)) "5 秒冷却中只应多一条被拒回执，实际 $($during.Count)"
  Save-C3Step "cannon_skill19" ([ordered]@{
    skill = 19; reload = $first.cooldownDelta; salvo = $first.salvo
    serverRemain = $live.cannonRemain; hudCannonCd = $denied.hudCannonCd
    denied = $denied.lastReason; toast = $denied.toast
    deniedAccepted = $deniedReceipt.accepted; deniedSalvo = $deniedReceipt.salvo
    deniedCooldownRemain = $deniedReceipt.cooldownDelta; deniedReceiptSeq = $deniedReceipt.seq
  })
  $ready = Wait-C3Condition {
    $server = Get-C3State "A"
    $ui = Get-C3Client
    if ((ConvertTo-C3Number $server.cannonRemain) -gt 0.05 -or
        (ConvertTo-C3Number $ui.hudCannonCd) -gt 0.05) { return $null }
    return $ui
  } "技能 19 火炮 5 秒后 HUD 与服务器同时就绪" 6
  $count = @(Get-C3Receipts "cannon").Count
  Send-C3Tap $script:c3Buttons.cannon_px
  $second = Wait-C3NewReceipt "cannon" $count 6
  Assert-C3 ($second.accepted -eq "true" -and $second.salvo -ne $first.salvo) "5 秒后的第二发火炮应实射成功 $($second | ConvertTo-Json -Compress)"
  Save-C3Step "cannon_reloaded_19" ([ordered]@{
    first = $first.salvo; second = $second.salvo; reload = $first.cooldownDelta; readyHud = $ready.hudCannonCd
  })
}

function Invoke-C3RepairProbe([int]$Skill, [double]$ExpectedHeal, [double]$ExpectedCooldown, [switch]$FinishAllTicks) {
  $beforeCount = @(Get-C3Receipts "repair").Count
  $null = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Get-C3Client
    if ($a.dead -ne "false" -or $a.skills -notmatch '(^|,)10(,|$)' -or
        (ConvertTo-C3Number $a.repairCdRemain) -gt 0.05 -or $ui.repairAvailable -ne "true") { return $null }
    if (-not $ui.ContainsKey("repair_px")) { return $null }
    return $a
  } "损管按钮真实可用且不在冷却" 8
  $hurt = Invoke-C3TorpedoDamageA 300
  $hpBefore = [double]$hurt.hp
  $expectedFirst = [math]::Min([double]$hurt.maxHp, $hpBefore + $ExpectedHeal)
  $ui = Wait-C3Condition {
    $sample = Get-C3Client
    if (-not (Test-C3ValueEqual $sample.hp ([string]$hpBefore)) -or $sample.ContainsKey("repair_px") -eq $false) { return $null }
    return $sample
  } "客户端同步鱼雷伤害后 HP $hpBefore 与可点按损管" 5
  Send-C3Tap $ui.repair_px
  $receipt = Wait-C3NewReceipt "repair" $beforeCount 5
  Assert-C3 ($receipt.accepted -eq "true" -and $receipt.kind -eq "repair") "损管点按未受理 $($receipt | ConvertTo-Json -Compress)"
  Assert-C3Close $receipt.cooldownDelta $ExpectedCooldown 0.1 "技能 $Skill 损管实际冷却"
  Assert-C3Close $receipt.hp $expectedFirst 0.001 "损管首次恢复"
  $immediate = Wait-C3State @{ repairHeal = $ExpectedHeal; repairCooldown = $ExpectedCooldown } "A" 3
  Assert-C3 ((ConvertTo-C3Number $immediate.repairCdRemain) -gt 0) "损管未进入冷却"
  $ui = Wait-C3Client @{ repairAvailable = "false" } 3
  Assert-C3 ([double]$ui.hp -ge [double]$receipt.hp) "客户端未收到首跳损管"
  $data = [ordered]@{
    skill = $Skill; hpBefore = $hpBefore; hpImmediate = $receipt.hp; heal = $immediate.repairHeal
    cooldown = $receipt.cooldownDelta; configuredCooldown = $immediate.repairCooldown
    repairUntilDelta = (ConvertTo-C3Number $immediate.repairAt) - (ConvertTo-C3Number $immediate.time)
    repairLabel = $ui.repairLabel
  }
  if ($FinishAllTicks) {
    $final = Wait-C3Condition {
      $a = Get-C3State "A"
      $expectedFinal = [math]::Min([double]$hurt.maxHp, $hpBefore + 10 * $ExpectedHeal)
      if ([math]::Abs((ConvertTo-C3Number $a.hp) - $expectedFinal) -gt 0.001) { return $null }
      if ((ConvertTo-C3Number $a.repairRemain) -gt 0.05) { return $null }
      return $a
    } "损管 1 次即时加 9 次周期恢复，共 $ExpectedHeal×10" 16
    $null = Wait-C3Client @{ hp = $final.hp; hudHp = $final.hp } 4
    $data.hpFinal = $final.hp
    $data.totalHeal = (ConvertTo-C3Number $final.hp) - $hpBefore
  }
  return $data
}

function Wait-C3Notice([string]$Needle, [string]$PickupId, [int]$Seconds = 7) {
  return Wait-C3Condition {
    $ui = Get-C3Client
    if ($ui.shownId -cne $PickupId -or -not $ui.shownText.Contains($Needle)) { return $null }
    if ($ui.shownText -notmatch '奖励已(到账|生效)：') { return $null }
    return @{ notice = $ui.shownText; id = $ui.shownId }
  } "客户端已确认奖励播报应包含 $Needle" $Seconds
}

function Wait-C3NoticeGone([int]$Seconds = 6) {
  return Wait-C3Condition {
    $ui = Get-C3Client
    if ($ui.notice -cne "none") { return $null }
    return $ui
  } "上一条奖励播报完全消失，避免下一条生效类播报排队过期" $Seconds
}

function Invoke-C3ChestReward([int]$Roll, [int]$Row, [string]$Needle, [string]$Tag = "") {
  $before = Get-C3State "A"
  Assert-C3 ($before.dead -eq "false") "宝箱 $Row 领取前 PC 应存活，实际 $($before.dead)"
  $batchBefore = [int]$before.chestBatch
  $oldChestId = $before.chestId
  $refresh = $null
  if ($before.chestActive -eq "true") {
    Assert-C3 ($batchBefore -eq 1) "仅首轮宝箱可直接 active，实际 batch=$batchBefore"
  } elseif ($before.chestActive -eq "false") {
    Assert-C3 ([double]$before.chestRespawn -gt [double]$before.time) "未激活宝箱应有真实刷新截止 $before"
    $refresh = Skip-C3ChestWait $batchBefore $script:c3LastChestClaimAt
    $before = Wait-C3State @{ chestActive = "true"; chestBatch = ($batchBefore + 1) } "A" 8
    Assert-C3 ($before.chestId -ne $oldChestId) "新批次复用了旧宝箱 $oldChestId"
    Assert-C3Close $before.chestActiveFrom ([double]$refresh.deadline) 0.01 "正式刷新时间应与到期回执对齐"
    $refresh.activeFrom = [double]$before.chestActiveFrom
  } else {
    throw "C3 宝箱状态异常 active=$($before.chestActive)"
  }
  Invoke-DuelCode server "return require('server.main').contestProbe.roll('chest',$Roll)" | Out-Null
  $markLine = Invoke-DuelCode server "local m=require('server.main'); local p=m.contestProbe.island_mark(-45,m.contestProbe.session('A').combat); return string.format('%.6f,%.6f',p.x,p.z)"
  $mx, $mz = $markLine.Split(",")
  $markX = [double]::Parse($mx, [Globalization.CultureInfo]::InvariantCulture)
  $markZ = [double]::Parse($mz, [Globalization.CultureInfo]::InvariantCulture)
  Move-C3Ship A $markX $markZ -45
  $ready = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Get-C3Client
    if ($a.dead -ne "false" -or $a.chestActive -ne "true" -or
        [math]::Abs((ConvertTo-C3Number $a.x) - $markX) -gt 1.5 -or
        [math]::Abs((ConvertTo-C3Number $a.z) - $markZ) -gt 1.5 -or
        -not (Test-C3Heading $a.heading -45)) { return $null }
    if ((ConvertTo-C3Number $a.cannonRemain) -gt 0.05 -or (ConvertTo-C3Number $ui.hudCannonCd) -gt 0.05 -or
        (ConvertTo-C3Number $a.sealRemain) -gt 0.05) { return $null }
    return @{ Server = $a; Client = $ui }
  } "宝箱 $Row 开炮前 PC 已航行至 island_mark 射位且火炮可用" 15
  $beforeAt = ConvertTo-C3Number $before.pickupAt
  $beforeId = $before.pickupId
  $shotBefore = @(Get-C3Receipts "cannon").Count
  Send-C3Tap $script:c3Buttons.cannon_px
  $receipt = Wait-C3NewReceipt "cannon" $shotBefore 5
  Assert-C3 ($receipt.accepted -eq "true" -and $receipt.kind -eq "cannon") "宝箱 $Row 的 PC 火炮应被受理 $($receipt | ConvertTo-Json -Compress)"
  $hit = Wait-C3Condition {
    $sample = Get-C3State "A"
    $at = ConvertTo-C3Number $sample.pickupAt
    if ($sample.pickupRow -ne [string]$Row -or $sample.pickupStatus -ne "confirmed" -or
        $sample.pickupId -ceq $beforeId -or [double]::IsNaN($at) -or $at -le $beforeAt) { return $null }
    return $sample
  } "宝箱 roll=$Roll 应只命中第 $Row 行并 confirmed" 6
  $expectedWallet = [double]$before.dbBalance
  $expectedDiamonds = [double]$before.diamonds
  $expectedXpQuarters = [double]$before.dbXpQuarters
  $expectedXpGain = 0
  if ($Row -eq 9 -or $Row -eq 10) {
    $xpToNext = if ($before.dbLevel -eq "1") { 100 } elseif ($before.dbLevel -eq "2") { 150 } else { 0 }
    Assert-C3 ($xpToNext -gt 0) "宝箱经验按主档本级门槛换算，未知等级 $($before.dbLevel)"
    $percent = if ($Row -eq 9) { 25 } else { 50 }
    $expectedXpGain = $xpToNext * 4 * $percent / 100
    Assert-C3 (Test-C3ValueEqual $hit.pickupXpQuarters ([string]$expectedXpGain)) "宝箱 $Row 领取面单经验应为 $expectedXpGain quarters，实际 $($hit.pickupXpQuarters)"
  } else {
    Assert-C3 ($hit.pickupXpQuarters -ceq "nil" -or (Test-C3ValueEqual $hit.pickupXpQuarters "0")) "宝箱 $Row 不携带经验，实际 $($hit.pickupXpQuarters)"
  }
  switch ($Row) {
    2 { $expectedWallet += 300 }
    3 { $expectedWallet += 500 }
    4 { $expectedWallet += 700 }
    5 { $expectedWallet += 1000 }
    6 { $expectedDiamonds += 50 }
    7 { $expectedDiamonds += 100 }
    8 { $expectedDiamonds += 200 }
    9 { $expectedXpQuarters += $expectedXpGain }
    10 { $expectedXpQuarters += $expectedXpGain }
    default { throw "未知宝箱奖励行 $Row" }
  }
  $baseTotalXp = if ($before.dbLevel -eq "2") { 100 } else { 0 }
  $expectedTotalXp = $baseTotalXp + $expectedXpQuarters / 4
  $settled = Wait-C3Condition {
    $sample = Get-C3State "A"
    $ui = Get-C3Client
    if (-not (Test-C3ValueEqual $sample.dbBalance ([string]$expectedWallet)) -or
        -not (Test-C3ValueEqual $sample.diamonds ([string]$expectedDiamonds)) -or
        -not (Test-C3ValueEqual $sample.dbXpQuarters ([string]$expectedXpQuarters)) -or
        -not (Test-C3ValueEqual $ui.balance ([string]$expectedWallet)) -or
        -not (Test-C3ValueEqual $ui.diamonds ([string]$expectedDiamonds)) -or
        -not (Test-C3ValueEqual $ui.xp ([string]($expectedXpQuarters / 4)))) { return $null }
    if (-not (Test-C3ValueEqual $sample.xpQuarters ([string]$expectedXpQuarters)) -or
        -not (Test-C3ValueEqual $sample.xp ([string]($expectedXpQuarters / 4))) -or
        -not (Test-C3ValueEqual $sample.totalXp ([string]$expectedTotalXp)) -or
        -not (Test-C3ValueEqual $sample.dbTotalXp ([string]$expectedTotalXp))) { return $null }
    if ($ui.shownId -cne $hit.pickupId -or -not $ui.shownText.Contains($Needle) -or
        $ui.shownText -notmatch '宝箱奖励已到账：') {
      throw "本次拾取 $($hit.pickupId)，最近显示 $($ui.shownId) $($ui.shownText)"
    }
    return @{ Server = $sample; Client = $ui }
  } "宝箱 $Row 入账后主档、双端经验和本次播报一致" 10
  $ui = $settled.Client
  Assert-C3 ((ConvertTo-C3Number $ui.shownRemaining) -gt 0.05) "宝箱 $Row 播报采样时已过期，剩余 $($ui.shownRemaining)"
  Assert-C3 ((ConvertTo-C3Number $ui.shownCooldown) -gt 0) "宝箱 $Row 播报时 HUD 应显示火炮冷却，实际 $($ui.shownCooldown)"
  Assert-C3 ($hit.pickupMoved -eq "nil") "宝箱不应携带迷航标志"
  $script:c3LastChestClaimAt = [double]$hit.pickupAt
  $stepName = if ($Tag) { "chest_${Tag}_row$Row" } else { "chest_row$Row" }
  Save-C3Step $stepName ([ordered]@{
    row = $Row; roll = $Roll; pickup = $hit.pickupId; batch = $hit.chestBatch; refresh = $refresh
    confirmed = $hit.pickupStatus; wallet = $settled.Server.dbBalance; diamonds = $settled.Server.diamonds
    xpQuarters = $settled.Server.xpQuarters; xp = $settled.Server.xp; xpToNext = $settled.Server.xpToNext
    totalXp = $settled.Server.totalXp; dbTotalXp = $settled.Server.dbTotalXp
    pickupXpQuarters = $hit.pickupXpQuarters
    notice = $ui.shownText; noticeRemain = $ui.shownRemaining; shownId = $ui.shownId
    hudCannonReady = $ready.Client.hudCannonCd; hudCannonCd = $ui.shownCooldown
    serverCannonRemain = $settled.Server.cannonRemain; salvoCooldown = $receipt.cooldownDelta
  })
  return $settled.Server
}

function Invoke-C3BottlePickup([string]$Actor, [int]$Roll, [int]$Row, [double]$X, [double]$Z) {
  if ($Actor -eq "A") { Wait-C3NoticeGone 6 | Out-Null }
  $before = Get-C3State $Actor
  $beforeAt = ConvertTo-C3Number $before.pickupAt
  Collect-C3Bottle $Actor $Roll $X $Z
  $after = Wait-C3Condition {
    $sample = Get-C3State $Actor
    $at = ConvertTo-C3Number $sample.pickupAt
    if ($sample.pickupRow -ne [string]$Row -or $sample.pickupStatus -ne "confirmed" -or
        [double]::IsNaN($at)) { return $null }
    if (-not [double]::IsNaN($beforeAt) -and $at -le $beforeAt) { return $null }
    return $sample
  } "船体接触漂流瓶 roll=$Roll 应命中第 $Row 行且已生效" 10
  Assert-C3 ($after.pickupXpQuarters -ceq "nil" -or (Test-C3ValueEqual $after.pickupXpQuarters "0")) "漂流瓶第 $Row 行不携带经验"
  return $after
}

function Invoke-C3RewardsScenario([string]$InitialSkill) {
  $initial = Wait-C3State @{ dead = "false"; level = "1"; xpQuarters = "0"; wallet = "0"; diamonds = "0";
    dbBalance = "0"; dbLevel = "1" } "A" 6
  Save-C3Step "start" ([ordered]@{
    firstSkill = $InitialSkill; hp = $initial.hp; maxHp = $initial.maxHp; wallet = $initial.dbBalance
    diamonds = $initial.diamonds; xp = $initial.xp; isolation = $initial.scope
  })

  Start-C3Helm -Bottles '20,-80;48,-80;76,-80;104,-80;132,-80;160,-80;188,-80;216,-80'
  Move-C3Ship A 130 10

  $row11 = Invoke-C3BottlePickup "A" 25 11 20 -80
  $ui11 = Wait-C3Notice "50_万贝里" $row11.pickupId
  Assert-C3 (Test-C3ValueEqual $row11.dbBalance "50") "漂流瓶11行后主档贝里应为50"
  Save-C3Step "bottle_row11" ([ordered]@{ row = 11; roll = 25; wallet = $row11.dbBalance; pickup = $ui11.id; notice = $ui11.notice })
  $row12 = Invoke-C3BottlePickup "A" 40 12 48 -80
  $ui12 = Wait-C3Notice "100_万贝里" $row12.pickupId
  Assert-C3 (Test-C3ValueEqual $row12.dbBalance "150") "漂流瓶12行后主档贝里应为150"
  Save-C3Step "bottle_row12" ([ordered]@{ row = 12; roll = 40; wallet = $row12.dbBalance; pickup = $ui12.id; notice = $ui12.notice })

  $hurt = Invoke-C3TorpedoDamageA 300
  $hpBeforeBottleHeal = [double]$hurt.hp
  $heal = Invoke-C3BottlePickup "A" 70 15 76 -80
  $expectedHealHp = [math]::Min([double]$heal.maxHp, $hpBeforeBottleHeal + 0.2 * [double]$heal.maxHp)
  Assert-C3Close $heal.hp $expectedHealHp 0.001 "漂流瓶15行应回复最大生命的20%"
  $ui15 = Wait-C3Notice "生命符（回复_20%）" $heal.pickupId
  Save-C3Step "bottle_row15" ([ordered]@{
    row = 15; roll = 70; hpBefore = $hpBeforeBottleHeal; hpAfter = $heal.hp; maxHp = $heal.maxHp
    heal = (ConvertTo-C3Number $heal.hp) - $hpBeforeBottleHeal; pickup = $ui15.id; notice = $ui15.notice
  })

  Move-C3Ship A 76 -80
  Move-C3Ship B 104 -40
  $storm = Invoke-C3BottlePickup "B" 80 16 104 -80
  $slowed = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Get-C3Client
    $delta = (ConvertTo-C3Number $a.stormAt) - (ConvertTo-C3Number $storm.pickupAt)
    if ((ConvertTo-C3Number $a.stormRemain) -le 0 -or [math]::Abs($delta - 10) -gt 0.001 -or
        [math]::Abs((ConvertTo-C3Number $a.speedFactor) - 0.5) -gt 0.001 -or $ui.rainFx -ne "true") { return $null }
    return @{ A = $a; UI = $ui }
  } "漂流瓶16行大风暴使50米内甲减速50%并出现客户端雨效" 4
  Assert-C3 ($slowed.A.hp -ceq $heal.hp) "大风暴不应直接扣血"
  Save-C3Step "bottle_row16_storm" ([ordered]@{
    row = 16; roll = 80; caster = "B"; stormSeconds = (ConvertTo-C3Number $slowed.A.stormAt) - (ConvertTo-C3Number $storm.pickupAt)
    speedFactor = $slowed.A.speedFactor; rainFx = $slowed.UI.rainFx; rainRemaining = $slowed.A.rainRemain
    hp = $slowed.A.hp
  })

  Move-C3Ship B 110 -108
  $boost = Invoke-C3BottlePickup "A" 60 14 132 -80
  $boosted = Wait-C3Condition {
    $a = Get-C3State "A"
    $delta = (ConvertTo-C3Number $a.boostAt) - (ConvertTo-C3Number $boost.pickupAt)
    if ([math]::Abs($delta - 10) -gt 0.001 -or (ConvertTo-C3Number $a.boostRemain) -le 0) { return $null }
    if ((ConvertTo-C3Number $a.speedFactor) -le 0.5) { return $null }
    return $a
  } "漂流瓶14行加速符持续10秒并实际提高速度倍率" 4
  $ui14 = Wait-C3Notice "加速符（10_秒）" $boost.pickupId
  Save-C3Step "bottle_row14" ([ordered]@{
    row = 14; roll = 60; boostSeconds = (ConvertTo-C3Number $boosted.boostAt) - (ConvertTo-C3Number $boost.pickupAt)
    speedBefore = $slowed.A.speedFactor; speedAfter = $boosted.speedFactor; pickup = $ui14.id; notice = $ui14.notice
  })

  Move-C3Ship B 174 -92
  $null = Wait-C3State @{ dead = "false"; hull = "true" } "B" 10
  $shield = Invoke-C3BottlePickup "A" 50 13 160 -80
  $guarded = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Wait-C3Client @{ hudShield = "true" } 2
    $delta = (ConvertTo-C3Number $a.shieldAt) - (ConvertTo-C3Number $shield.pickupAt)
    if ([math]::Abs($delta - 10) -gt 0.001 -or (ConvertTo-C3Number $a.shieldRemain) -le 0 -or
        $ui.hudShield -ne "true") { return $null }
    return @{ A = $a; UI = $ui }
  } "漂流瓶13行护盾持续10秒并在客户端生效" 4
  $ui13 = Wait-C3Notice "无敌盾（10_秒）" $shield.pickupId
  $aBeforeFire = Get-C3State "A"
  $hpBeforeShot = $aBeforeFire.hp
  $aimX = ([double]$aBeforeFire.x).ToString("F3", [Globalization.CultureInfo]::InvariantCulture)
  $aimZ = ([double]$aBeforeFire.z).ToString("F3", [Globalization.CultureInfo]::InvariantCulture)
  $fireRaw = Invoke-DuelCode server "return require('server.main').c3SkillProbe.bot_fire_at('cannon',$aimX,$aimZ)"
  $botFire = Read-ProbeFields $fireRaw "C3_BOT_FIRE"
  Assert-C3 ($botFire.accepted -eq "true" -and $botFire.salvo -cne "nil") "护盾期间乙真实开炮失败，实际 $fireRaw"
  $botSalvo = $botFire.salvo
  $blocked = Wait-C3Condition {
    $a = Get-C3State "A"
    if ((ConvertTo-C3Number $a.activeSalvos) -ne 0) { return $null }
    return $a
  } "护盾吸收机器人炮弹后区域清空" 5
  Assert-C3 ([double](Get-C3State "B").cannonRemain -gt 0) "乙开炮后应进入真实火炮冷却"
  Assert-C3Close $blocked.hp ([double]$hpBeforeShot) 0.001 "护盾期间受炮击不应掉血"
  Assert-C3 ((ConvertTo-C3Number $guarded.A.shieldRemain) -gt 0) "吸收炮弹时护盾尚未过期"
  Save-C3Step "bottle_row13" ([ordered]@{
    row = 13; roll = 50; shieldSeconds = (ConvertTo-C3Number $guarded.A.shieldAt) - (ConvertTo-C3Number $shield.pickupAt)
    hp = $blocked.hp; botSalvo = $botSalvo; pickup = $ui13.id; notice = $ui13.notice
  })

  $driftBefore = Get-C3State "A"
  Invoke-DuelCode server "return require('server.main').c3SkillProbe.arm_drift_rng(220,-140)" | Out-Null
  try {
    $null = Invoke-C3BottlePickup "A" 81 17 188 -80
  } finally {
    Invoke-DuelCode server "return require('server.main').c3SkillProbe.disarm_drift_rng()" | Out-Null
  }
  $drifted = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Get-C3Client
    if ($a.pickupRow -ne "17" -or $a.pickupMoved -ne "true" -or $a.pickupStatus -ne "confirmed") { return $null }
    $movedX = [math]::Abs((ConvertTo-C3Number $a.x) - (ConvertTo-C3Number $driftBefore.x))
    $movedZ = [math]::Abs((ConvertTo-C3Number $a.z) - (ConvertTo-C3Number $driftBefore.z))
    if ($movedX -le 0.1 -and $movedZ -le 0.1) { return $null }
    if ([math]::Abs((ConvertTo-C3Number $ui.x) - (ConvertTo-C3Number $a.x)) -gt 1 -or
        [math]::Abs((ConvertTo-C3Number $ui.z) - (ConvertTo-C3Number $a.z)) -gt 1) { return $null }
    return @{ A = $a; UI = $ui }
  } "漂流瓶17行迷航把甲实际移离原位且客户端同步服务端落点" 6
  $ui17 = Wait-C3Notice "迷航_·_已安全转移" $drifted.A.pickupId
  Assert-C3 ((ConvertTo-C3Number $drifted.A.x) -ne (ConvertTo-C3Number $driftBefore.x)) "迷航应改变实际坐标"
  Save-C3Step "bottle_row17" ([ordered]@{
    row = 17; roll = 81; moved = $drifted.A.pickupMoved
    from = "$($driftBefore.x),$($driftBefore.z)"; to = "$($drifted.A.x),$($drifted.A.z)"
    client = "$($drifted.UI.x),$($drifted.UI.z)"; pickup = $ui17.id; notice = $ui17.notice
  })

  $controls = @("cannon", "torpedo", "sprint")
  $countsBefore = @{}
  foreach ($control in $controls) { $countsBefore[$control] = @(Get-C3Receipts $control).Count }
  $seal = Invoke-C3BottlePickup "A" 100 18 216 -80
  $sealed = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Get-C3Client
    $delta = (ConvertTo-C3Number $a.sealAt) - (ConvertTo-C3Number $seal.pickupAt)
    if ([math]::Abs($delta - 10) -gt 0.001 -or (ConvertTo-C3Number $a.sealRemain) -le 0) { return $null }
    if ((ConvertTo-C3Number $ui.hudCannonCd) -gt 0.05 -or (ConvertTo-C3Number $ui.hudTorpedoCd) -gt 0.05 -or
        (ConvertTo-C3Number $ui.hudSprintCd) -gt 0.05) { return $null }
    return @{ A = $a; UI = $ui }
  } "漂流瓶18行封印10秒且三类攻击控件初始可用" 4
  foreach ($control in $controls) {
    Send-C3Tap $script:c3Buttons["${control}_px"]
  }
  $ui18 = Wait-C3Notice "封印（禁攻_10_秒）" $seal.pickupId
  $denied = Wait-C3Condition {
    $ui = Get-C3Client
    if ([int]$ui.sealedFeedback -eq [int]$sealed.UI.sealedFeedback + $controls.Count) { return $ui }
  } "三次点按都应收到封印提示" 5
  $denials = foreach ($control in $controls) {
    $deniedReceipt = Wait-C3NewReceipt $control $countsBefore[$control] 3
    Assert-C3 ($deniedReceipt.accepted -eq "false" -and $deniedReceipt.reason -eq "sealed" -and
        [double]$deniedReceipt.sealRemaining -gt 0 -and
        $deniedReceipt.kind -eq $control -and $deniedReceipt.salvo -eq "nil") "封印中 $control 应由服务端拒绝且不出膛 $($deniedReceipt | ConvertTo-Json -Compress)"
    [ordered]@{ control = $control; reason = $denied.lastReason; sealRemaining = $deniedReceipt.sealRemaining;
      accepted = $deniedReceipt.accepted; serverReason = $deniedReceipt.reason; seq = $deniedReceipt.seq }
    Assert-C3 (@(Get-C3Receipts $control).Count -eq ($countsBefore[$control] + 1)) "封印中 $control 只应产生一条被拒回执，实际 $((Get-C3Receipts $control).Count)"
  }
  $afterSeal = Get-C3State "A"
  Assert-C3 ($afterSeal.hp -ceq $sealed.A.hp) "被封印的三种操作不应改变生命"
  Save-C3Step "bottle_row18_seal" ([ordered]@{
    row = 18; roll = 100; sealSeconds = (ConvertTo-C3Number $afterSeal.sealAt) - (ConvertTo-C3Number $seal.pickupAt)
    denied = @($denials | ForEach-Object { "$($_.control):$($_.reason)" }) -join ","; pickup = $ui18.id; notice = $ui18.notice
    sealRemaining = @($denials.sealRemaining); feedbackCount = [int]$denied.sealedFeedback - [int]$sealed.UI.sealedFeedback
    receipts = @($denials | ForEach-Object { "$($_.control):$($_.accepted):$($_.serverReason):#$($_.seq)" }) -join ","
  })

  Move-C3Ship A 235 -42
  Move-C3Ship A 235 48
  $rows = @(
    @{ Roll = 20; Row = 2; Need = "300_万贝里" }, @{ Roll = 35; Row = 3; Need = "500_万贝里" },
    @{ Roll = 50; Row = 4; Need = "700_万贝里" }, @{ Roll = 60; Row = 5; Need = "1,000_万贝里" },
    @{ Roll = 75; Row = 6; Need = "50_钻石" }, @{ Roll = 85; Row = 7; Need = "100_钻石" },
    @{ Roll = 90; Row = 8; Need = "200_钻石" }, @{ Roll = 97; Row = 9; Need = "25_经验" },
    @{ Roll = 100; Row = 10; Need = "50_经验" }
  )
  foreach ($item in $rows) {
    Invoke-C3ChestReward $item.Roll $item.Row $item.Need | Out-Null
  }
  $afterChest = Wait-C3State @{
    dead = "false"; level = "1"; xpQuarters = "300"; xp = "75"; dbBalance = "2650"
    diamonds = "350"; dbXpQuarters = "300"
  } "A" 4
  $uiChest = Wait-C3Client @{ hp = $afterChest.hp; balance = "2650"; diamonds = "350"; xp = "75" } 4
  Save-C3Step "chests_done" ([ordered]@{
    rows = "2..10"; wallet = $afterChest.dbBalance; diamonds = $afterChest.diamonds
    xp = $afterChest.xp; xpQuarters = $afterChest.xpQuarters; hudDiamonds = $uiChest.diamonds
  })

  Invoke-DuelCode server "return require('server.main').contestProbe.verify()" | Out-Null
  $persisted = Wait-C3Condition {
    $fresh = Invoke-DuelCode server "return require('server.main').contestProbe.fresh"
    if ($fresh -eq "pending") { return $null }
    return $fresh
  } "等待主档落盘复核" 10
  $persistedA = @($persisted -split "\r?\n" | Where-Object { $_ -match "^A\s" })[0]
  Assert-C3 ($persistedA -match " balance=2650 " -and $persistedA -match " diamonds=350 " -and
      $persistedA -match " level=1 " -and $persistedA -match " xp=75(\.0+)? ") "最终持久主档与17行奖励累计不符：$persistedA"
  $finalUi = Wait-C3Client @{ balance = "2650"; diamonds = "350"; xp = "75"; level = "1" } 4
  Save-C3Step "rewards_final" ([ordered]@{
    rows = 17; chestRows = "2..10"; bottleRows = "11..18"; wallet = 2650; diamonds = 350
    xp = 75; level = 1; hudBalance = $finalUi.balance; hudDiamonds = $finalUi.diamonds
    persisted = ($persistedA -replace "\s+", " ").Trim()
  })
}

function Invoke-C3Skills {
  $expectedFirst = [string]$FirstSkill
  $targetSecond = $case.second
  $script:c3LastChestClaimAt = $null
  $report.phase = "c3_skills_$Scenario"
  Save-Report
  try {
    Read-DuelProbe server m1_contest_probe | Out-Null
    $boot = Read-ProbeFields (Read-DuelProbe server m1_skill_session_probe) C3_SKILL
    if ($boot.scope -cne $TestScope -or $boot.entry -cne $serverEntry -or $boot.voyage -cne $serverVoyage -or
        $boot.run -cne $report.runtime.server.run -or $boot.skills -cne $expectedFirst -or
        $boot.level -ne "1" -or $boot.xpQuarters -ne "0" -or $boot.wallet -ne "0" -or $boot.dead -ne "false") {
      throw "本局需要全新首选 $expectedFirst 的隔离档，实测 $($boot | ConvertTo-Json -Compress)"
    }
    Read-DuelProbe client m1_skill_session_probe | Out-Null
    $script:c3Buttons = Read-ProbeFields (Read-DuelProbe client m1_weapon_probe) "M1_A3"
    Assert-C3 ($script:c3Buttons.entry -ceq $serverEntry -and $script:c3Buttons.voyage -ceq $serverVoyage) "C3 武器控件绑定到旧船 $($script:c3Buttons.entry) $($script:c3Buttons.voyage)"
    foreach ($control in @("cannon_px", "torpedo_px", "sprint_px")) {
      Assert-C3 ($script:c3Buttons.ContainsKey($control)) "C3 缺少 $control 点按坐标"
    }
    $botBoot = Wait-C3State @{ present = "true"; dead = "false"; hull = "true"; skills = "10" } "B" 25
    $script:c3EntryB = $botBoot.entry
    $pcBoot = Wait-C3Client @{ dead = "false"; skills = $expectedFirst; pendingChoices = "0"; controllable = "true" } 10
    Save-C3Step "ready" ([ordered]@{
      scope = $boot.scope; run = $boot.run; entry = $boot.entry; voyage = $boot.voyage
      firstSkill = $pcBoot.skills; hp = $pcBoot.hp; maxHp = $pcBoot.maxHp; botEntry = $botBoot.entry
    })

    if ($Scenario -ne "Rewards") { Start-C3Helm }
    if ($Scenario -eq "Skill1") { Invoke-C3Ram }
    if ($Scenario -eq "Skill23") {
      $a = Wait-C3State @{ dead = "false"; level = "1"; skills = "23"; maxHp = "550"; hp = "550" } "A" 6
      $ui = Wait-C3Client @{ skills = "23"; maxHp = "550"; hudMaxHp = "550"; hudHp = "550" } 6
      Save-C3Step "reinforcement_23" ([ordered]@{
        skill = 23; level = $a.level; baseHp = 500; maxHp = $a.maxHp; hp = $a.hp
        hudMaxHp = $ui.hudMaxHp; reinforcement = "10%"
      })
    }
    if ($targetSecond) { Invoke-C3LearnSecond $FirstSkill $targetSecond | Out-Null }
    switch ($Scenario) {
      "Skill1" { Invoke-C3TorpedoProbe 2 22 10 }
      "Skill6" { Invoke-C3TorpedoProbe 6 20 9 -CheckGate }
      "Skill10" {
        $repair = Invoke-C3RepairProbe 10 10 60 -FinishAllTicks
        Save-C3Step "repair_skill10" $repair
      }
      "Skill11" {
        $repair = Invoke-C3RepairProbe 11 15 60 -FinishAllTicks
        Save-C3Step "repair_skill11" $repair
      }
      "Skill15" {
        $repair = Invoke-C3RepairProbe 15 10 53
        Save-C3Step "repair_skill15" $repair
      }
      "Skill19" {
        Invoke-C3CannonReloadProbe
        Wait-C3BotRestored 25 | Out-Null
        $level2 = Wait-C3State @{
          dead = "false"; level = "2"; skills = "1,19"; xpQuarters = "0"; xp = "0"
          xpToNext = "150"; totalXp = "100"; dbXpQuarters = "0"; dbTotalXp = "100"; dbLevel = "2"
        } "A" 6
        $null = Wait-C3Client @{ level = "2"; skills = "1,19"; xp = "0"; balance = $level2.dbBalance } 6
        $firstXp = Invoke-C3ChestReward 97 9 "37.5_经验" "skill19_xp1"
        Assert-C3 ((Test-C3ValueEqual $firstXp.xpQuarters "150") -and (Test-C3ValueEqual $firstXp.xp "37.5") -and
            (Test-C3ValueEqual $firstXp.xpToNext "150") -and (Test-C3ValueEqual $firstXp.totalXp "137.5") -and
            (Test-C3ValueEqual $firstXp.dbTotalXp "137.5")) "2 级第一箱 25% 应为 37.5/150、累计 137.5，实际 $($firstXp | ConvertTo-Json -Compress)"
        $secondXp = Invoke-C3ChestReward 97 9 "37.5_经验" "skill19_xp2"
        Assert-C3 ((Test-C3ValueEqual $secondXp.xpQuarters "300") -and (Test-C3ValueEqual $secondXp.xp "75") -and
            (Test-C3ValueEqual $secondXp.xpToNext "150") -and (Test-C3ValueEqual $secondXp.totalXp "175") -and
            (Test-C3ValueEqual $secondXp.dbTotalXp "175") -and $secondXp.level -eq "2") "2 级第二箱后应为 75/150、累计 175，实际 $($secondXp | ConvertTo-Json -Compress)"
        Save-C3Step "xp_level2_two_quarters" ([ordered]@{
          level = $secondXp.level; afterFirst = "37.5/150"; afterSecond = "75/150"
          firstQuarters = $firstXp.xpQuarters; secondQuarters = $secondXp.xpQuarters
          totalXp = $secondXp.totalXp; dbTotalXp = $secondXp.dbTotalXp
        })
      }
      "Skill23" {
        $a = Wait-C3State @{ level = "2"; skills = "23,24"; maxHp = "720"; hp = "710" } "A" 6
        $ui = Wait-C3Client @{ level = "2"; skills = "23,24"; maxHp = "720"; hudMaxHp = "720"; hp = "710"; hudHp = "710" } 6
        Save-C3Step "reinforcement_24" ([ordered]@{
          skill = 24; level = $a.level; hpBefore = 650; maxHpBefore = 660; maxHpAfter = $a.maxHp
          hp = $a.hp; hudHp = $ui.hudHp; hudMaxHp = $ui.hudMaxHp; baseHpAtLevel2 = 600; reinforcement = "20%"
        })
      }
      "Rewards" { Invoke-C3RewardsScenario $boot.skills }
    }
    $report.c3.passed = $true
  } finally {
    $status = Get-EditorStatus
    if ($status.in_game_runtime -and $status.play_session -ceq $report.play_session) {
      try {
        Invoke-DuelCode client @'
local m = require("client.main")
if m.c3SkillProbe then m.c3SkillProbe.stop() end
if m.weaponProbe then m.weaponProbe.stop() end
return "stopped"
'@ | Out-Null
        Wait-Duel {
          $line = Invoke-DuelCode server @'
local m = require("server.main")
if m.c3SkillProbe then m.c3SkillProbe.stop() end
local p = m.contestProbe
return p and p.stop() or "absent"
'@
          if ($line -eq "absent" -or $line -match " clean=true ") { return $line }
        } "回收技能探针和机器人" 25 | Out-Null
      } catch {
        $report.c3.cleanupError = [string]$_
        if ($report.c3.passed) { throw }
      }
    }
    Save-Report
  }
}
