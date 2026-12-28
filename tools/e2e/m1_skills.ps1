# #41 M1 技能与奖励统一验收。由 m0_smoke.ps1 在 PC 正常首选后调用；不改宿主、编辑器或主检查脚本。
$script:c3SkillNames = @("Skill1", "Skill6", "Skill10", "Skill11", "Skill15", "Skill19", "Skill23", "Rewards")
$script:c3FirstSkills = @{
  Skill1 = "1"; Skill6 = "1"; Skill10 = "10"; Skill11 = "10"
  Skill15 = "10"; Skill19 = "1"; Skill23 = "23"; Rewards = ""
}
$script:c3SecondSkills = @{ Skill1 = "2"; Skill6 = "6"; Skill11 = "11"; Skill15 = "15"; Skill19 = "19"; Skill23 = "24" }
$script:c3Receiver = $null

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

function Invoke-C3Code([string]$Platform, [string]$Source) {
  return Invoke-DuelCode $Platform $Source
}

function Get-C3State([string]$Side = "A") {
  $line = Invoke-C3Code server "return require('server.main').c3SkillProbe.read('$Side')"
  $state = Read-ProbeFields $line "C3_SKILL"
  $expectedEntry = if ($Side -eq "B") { $script:c3EntryB } else { $script:c3EntryA }
  if ($state.run -cne $script:c3Run -or ($expectedEntry -and $state.entry -cne $expectedEntry)) {
    throw "C3 运行或主档已切换 $line"
  }
  return $state
}

function Get-C3Client {
  $line = Invoke-C3Code client "return require('client.main').c3SkillProbe.read()"
  $state = Read-ProbeFields $line "C3_SKILL"
  if ($state.run -cne $script:c3Run -or $state.entry -cne $script:c3EntryA) {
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
  $left = ConvertTo-C3Number $Actual
  $right = ConvertTo-C3Number $Expected
  return -not [double]::IsNaN($left) -and -not [double]::IsNaN($right) -and $left -eq $right
}

function Wait-C3State($Expected, [string]$Side = "A", [int]$Seconds = 15) {
  return Wait-C3Condition {
    $actual = Get-C3State $Side
    foreach ($name in $Expected.Keys) {
      if (-not (Test-C3ValueEqual $actual[$name] ([string]$Expected[$name]))) { return $null }
    }
    return $actual
  } "服务端 $Side $(($Expected.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')" $Seconds
}

function Wait-C3Client($Expected, [int]$Seconds = 12) {
  return Wait-C3Condition {
    $actual = Get-C3Client
    foreach ($name in $Expected.Keys) {
      if (-not (Test-C3ValueEqual $actual[$name] ([string]$Expected[$name]))) { return $null }
    }
    return $actual
  } "客户端 $(($Expected.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')" $Seconds
}

function Send-C3Tap([string]$Point) {
  if ($Point -notmatch '^(-?\d+),(-?\d+)$') { throw "C3 缺少可点按像素坐标，实际 $Point" }
  $res = Invoke-CliJson @("input", "touch", $Matches[1], $Matches[2], "--phase", "tap")
  if (-not $res.Data.success) { throw "C3 点按 $Point 失败 $($res.Raw)" }
}

function Set-C3Arena([double]$AX = 120, [double]$BX = 108, [double]$Z = 60, [double]$Heading = 270) {
  Invoke-C3Code server "return require('server.main').c3SkillProbe.place('A',$AX,$Z,$Heading)" | Out-Null
  Invoke-C3Code server "return require('server.main').c3SkillProbe.place('B',$BX,$Z,$Heading)" | Out-Null
  return Wait-C3Condition {
    $a = Get-C3State "A"
    $b = Get-C3State "B"
    if ($a.present -ne "true" -or $b.present -ne "true") { return $null }
    if ([math]::Abs((ConvertTo-C3Number $a.x) - $AX) -gt 1 -or
        [math]::Abs((ConvertTo-C3Number $a.z) - $Z) -gt 1 -or
        [math]::Abs((ConvertTo-C3Number $b.x) - $BX) -gt 1 -or
        [math]::Abs((ConvertTo-C3Number $b.z) - $Z) -gt 1) { return $null }
    return @{ A = $a; B = $b }
  } "船体位置 A=$AX,$Z B=$BX,$Z" 6
}

function Get-C3Receipts([string]$Kind = "") {
  $safe = $Kind -replace "[^a-zA-Z0-9_]", ""
  $raw = Invoke-C3Code server "return require('server.main').c3SkillProbe.receipts('$safe')"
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

function Save-C3Data([string]$Name, $Data, [switch]$Screenshot) {
  if ($Screenshot) {
    Save-C3Step $Name $Data -Screenshot
  } else {
    Save-C3Step $Name $Data
  }
}

function Invoke-C3Ram {
  $before = Wait-C3Condition {
    $a = Get-C3State "A"
    $b = Get-C3State "B"
    if ($a.dead -ne "false" -or $b.dead -ne "false" -or $a.skills -cne "1" -or
        $a.hp -notmatch '^500(\.0+)?$' -or $b.hp -notmatch '^500(\.0+)?$') { return $null }
    return @{ A = $a; B = $b }
  } "撞角前双方满血且 PC 已学 1" 8
  # 两船同向，甲正对乙的船艉；间隔 3.5 米小于 5 米接触直径，只有甲处于有效艏向锥。
  Invoke-C3Code server "return require('server.main').c3SkillProbe.place('A',120,60,270)" | Out-Null
  Invoke-C3Code server "return require('server.main').c3SkillProbe.place('B',116.5,60,270)" | Out-Null
  $hit = Wait-C3Condition {
    $a = Get-C3State "A"
    $b = Get-C3State "B"
    if ($a.hp -notmatch '^350(\.0+)?$' -or $b.hp -notmatch '^300(\.0+)?$') { return $null }
    return @{ A = $a; B = $b }
  } "撞角后甲 350、乙 300" 4
  $ui = Wait-C3Client @{ hp = "350"; maxHp = "500" } 4
  Assert-C3Close $hit.A.ramCooldown 2 0.001 "撞角配置冷却"
  Assert-C3Close $hit.A.ramRemain 2 0.75 "撞角实际冷却余量"
  Assert-C3Close $hit.A.ramDamage 200 0.001 "撞角对外伤害应为甲最大生命 40%"
  Assert-C3Close $hit.A.ramSelfDamage 150 0.001 "撞角自损应为甲最大生命 30%"
  Save-C3Data "ram_hit" ([ordered]@{
    skill = 1; hp = $hit.A.hp; maxHp = $hit.A.maxHp; targetHp = $hit.B.hp
    targetDamage = 500 - (ConvertTo-C3Number $hit.B.hp)
    selfDamage = 500 - (ConvertTo-C3Number $hit.A.hp)
    cooldown = $hit.A.ramCooldown; remaining = $hit.A.ramRemain; hudHp = $ui.hudHp
  }) -Screenshot
  Invoke-C3Code server "return require('server.main').contestProbe.duel()" | Out-Null
  Start-Sleep -Milliseconds 350
}

function Wait-C3BotRestored([int]$Seconds = 25) {
  return Wait-C3Condition {
    $b = Get-C3State "B"
    if ($b.dead -ne "false" -or $b.hull -ne "true" -or
        (ConvertTo-C3Number $b.shieldRemain) -gt 0.05) { return $null }
    return $b
  } "机器人正常复活、船体回场且复活护盾结束" $Seconds
}

function Invoke-C3KillBotForXp([int]$Ordinal) {
  $beforeCount = @(Get-C3Receipts "cannon").Count
  $null = Wait-C3Condition {
    $a = Get-C3State "A"
    $b = Get-C3State "B"
    $ui = Get-C3Client
    if ($b.dead -ne "false" -or $b.hull -ne "true" -or $b.maxHp -ne "500") { return $null }
    if ((ConvertTo-C3Number $b.shieldRemain) -gt 0.05) { return $null }
    if ((ConvertTo-C3Number $a.cannonRemain) -gt 0.05 -or (ConvertTo-C3Number $ui.hudCannonCd) -gt 0.05) { return $null }
    return $true
  } "第 $Ordinal 次击杀前炮已装填、目标无护盾" 12
  $arena = Set-C3Arena 120 108
  Invoke-C3Code server "return require('server.main').c3SkillProbe.hp('B',40)" | Out-Null
  $null = Wait-C3State @{ hp = "40" } "B" 3
  Send-C3Tap $script:c3Buttons.cannon_px
  $receipt = Wait-C3NewReceipt "cannon" $beforeCount 6
  Assert-C3 ($receipt.accepted -eq "true") "第 $Ordinal 次击杀炮击未被服务端受理，实际 $($receipt | ConvertTo-Json -Compress)"
  $dead = Wait-C3State @{ dead = "true"; hp = "0" } "B" 6
  # 1 级击沉得 50 经验（200 quarters）；升到 2 级清零本级经验。
  $a = Wait-C3Condition {
    $sample = Get-C3State "A"
    if ($sample.level -eq "1" -and $sample.xpQuarters -eq "200" -and
        (Test-C3ValueEqual $sample.xp "50") -and (Test-C3ValueEqual $sample.totalXp "50") -and
        (Test-C3ValueEqual $sample.dbXpQuarters "200") -and $Ordinal -eq 1) { return $sample }
    if ($sample.level -eq "2" -and $sample.xpQuarters -eq "0" -and $Ordinal -eq 2) { return $sample }
    return $null
  } "第 $Ordinal 次击杀后 PC 经验门槛不符，实际死亡 $($dead.death)" 5
  Save-C3Data "kill_$Ordinal" ([ordered]@{
    ordinal = $Ordinal; ammo = "霰弹"; hpBeforeShot = $arena.B.hp; targetHp = $dead.hp
    xp = $a.xp; xpQuarters = $a.xpQuarters; totalXp = $a.totalXp; level = $a.level
    dbXpQuarters = $a.dbXpQuarters; wallet = $a.dbBalance; salvoDelta = $receipt.cooldownDelta
  })
  return $a
}

function Invoke-C3LearnSecond([int]$First, [int]$Target) {
  $prepared = Invoke-C3Code server "return require('server.main').c3SkillProbe.prepare($First,$Target)"
  if ($prepared -notmatch "^C3_PREPARE first=$First target=$Target ") { throw "C3 发牌准备回执异常 $prepared" }
  Invoke-C3KillBotForXp 1 | Out-Null
  Wait-C3BotRestored 25 | Out-Null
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
  Save-C3Data "choice_$Target" ([ordered]@{
    offered = $serverChoice.choices; picked = $Target; level = $serverChoice.level
    xp = $serverChoice.xp; wallet = $serverChoice.dbBalance; panelOpen = $clientChoice.open
    point = $clientChoice["skill${Target}_px"]
  })
  Send-C3Tap $clientChoice["skill${Target}_px"]
  $learned = Wait-C3State @{ level = "2"; skills = "$First,$Target"; pendingChoices = "0" } "A" 8
  $ui = Wait-C3Client @{ skills = "$First,$Target"; pendingChoices = "0"; open = "false" } 8
  Save-C3Data "learned_$Target" ([ordered]@{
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
  } "鱼雷测试前 PC 存活且装填就绪" 8
  Assert-C3Close (Get-C3State "A").torpedoSpeed $ExpectedSpeed 0.001 "技能 $Skill 鱼雷速度"
  Assert-C3Close (Get-C3State "A").torpedoCooldownTotal $ExpectedReload 0.001 "技能 $Skill 鱼雷冷却配置"
  Invoke-C3Code server "return require('server.main').c3SkillProbe.place('A',120,60,270)" | Out-Null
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
  Save-C3Data "torpedo_skill$Skill" $data -Screenshot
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
    } "鱼雷冷却结束后 HUD 可再次开火" 4
    $count = @(Get-C3Receipts "torpedo").Count
    Send-C3Tap $script:c3Buttons.torpedo_px
    $second = Wait-C3NewReceipt "torpedo" $count 6
    Assert-C3 ($second.accepted -eq "true" -and $second.salvo -ne $first.salvo) "冷却结束后的第二枚鱼雷应实射成功 $($second | ConvertTo-Json -Compress)"
    Assert-C3Close $second.cooldownDelta $ExpectedReload 0.08 "第二枚鱼雷回执冷却"
    Save-C3Data "torpedo_reloaded_$Skill" ([ordered]@{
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
  } "火炮冷却验证前 PC 存活且装填就绪" 8
  Assert-C3Close (Get-C3State "A").cannonCooldownTotal 5 0.001 "技能 19 火炮冷却配置"
  Invoke-C3Code server "return require('server.main').c3SkillProbe.place('A',120,60,270)" | Out-Null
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
  Save-C3Data "cannon_skill19" ([ordered]@{
    skill = 19; reload = $first.cooldownDelta; salvo = $first.salvo
    serverRemain = $live.cannonRemain; hudCannonCd = $denied.hudCannonCd
    denied = $denied.lastReason; toast = $denied.toast
    deniedAccepted = $deniedReceipt.accepted; deniedSalvo = $deniedReceipt.salvo
    deniedCooldownRemain = $deniedReceipt.cooldownDelta; deniedReceiptSeq = $deniedReceipt.seq
  }) -Screenshot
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
  Save-C3Data "cannon_reloaded_19" ([ordered]@{
    first = $first.salvo; second = $second.salvo; reload = $first.cooldownDelta; readyHud = $ready.hudCannonCd
  })
}

function Invoke-C3RepairProbe([int]$Skill, [double]$ExpectedHeal, [double]$ExpectedCooldown, [switch]$FinishAllTicks) {
  $beforeCount = @(Get-C3Receipts "repair").Count
  $null = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Get-C3Client
    if ($a.dead -ne "false" -or $a.skills -notmatch '(^|,)10(,|$)' -or
        (ConvertTo-C3Number $a.repairCdRemain) -gt 0.05 -or $a.repairAvailable -eq "false") { return $null }
    if (-not $ui.ContainsKey("repair_px")) { return $null }
    return $a
  } "损管按钮真实可用且不在冷却" 8
  # 先到已实测可开炮的港外射位 120,60，避免港内周期回血叠加到损管恢复量。
  Invoke-C3Code server "return require('server.main').c3SkillProbe.place('A',120,60,270)" | Out-Null
  $null = Wait-C3Condition {
    $a = Get-C3State "A"
    if ([math]::Abs((ConvertTo-C3Number $a.x) - 120) -gt 1 -or
        [math]::Abs((ConvertTo-C3Number $a.z) - 60) -gt 1) { return $null }
    return $a
  } "损管取样前 PC 已到港外 120,60" 4
  Invoke-C3Code server "return require('server.main').c3SkillProbe.hp('A',300)" | Out-Null
  $null = Wait-C3State @{ hp = "300" } "A" 3
  $ui = Wait-C3Condition {
    $sample = Get-C3Client
    if ((ConvertTo-C3Number $sample.hp) -ne 300 -or $sample.ContainsKey("repair_px") -eq $false) { return $null }
    return $sample
  } "客户端 HP 300 与可点按损管" 3
  Send-C3Tap $ui.repair_px
  $receipt = Wait-C3NewReceipt "repair" $beforeCount 5
  Assert-C3 ($receipt.accepted -eq "true" -and $receipt.kind -eq "repair") "损管点按未受理 $($receipt | ConvertTo-Json -Compress)"
  Assert-C3Close $receipt.cooldownDelta $ExpectedCooldown 0.1 "技能 $Skill 损管实际冷却"
  $immediate = Wait-C3Condition {
    $a = Get-C3State "A"
    $expected = 300 + $ExpectedHeal
    if ((ConvertTo-C3Number $a.hp) -ne $expected -or $a.repairHeal -cne [string]$ExpectedHeal -or
        $a.repairCooldown -cne [string]$ExpectedCooldown -or (ConvertTo-C3Number $a.repairCdRemain) -le 0) { return $null }
    return $a
  } "技能 $Skill 损管即时恢复 $ExpectedHeal 并进入冷却" 3
  $ui = Wait-C3Client @{ hp = [string](300 + $ExpectedHeal); repairAvailable = "false" } 3
  $data = [ordered]@{
    skill = $Skill; hpBefore = 300; hpImmediate = $immediate.hp; heal = $immediate.repairHeal
    cooldown = $receipt.cooldownDelta; configuredCooldown = $immediate.repairCooldown
    repairUntilDelta = (ConvertTo-C3Number $immediate.repairAt) - (ConvertTo-C3Number $immediate.time)
    repairLabel = $ui.repairLabel
  }
  if ($FinishAllTicks) {
    $final = Wait-C3Condition {
      $a = Get-C3State "A"
      $expectedFinal = 300 + 10 * $ExpectedHeal
      if ([math]::Abs((ConvertTo-C3Number $a.hp) - $expectedFinal) -gt 0.001) { return $null }
      if ((ConvertTo-C3Number $a.repairRemain) -gt 0.05) { return $null }
      return $a
    } "损管 1 次即时加 9 次周期恢复，共 $ExpectedHeal×10" 13
    $data.hpFinal = $final.hp
    $data.totalHeal = (ConvertTo-C3Number $final.hp) - 300
  }
  return $data
}

function Test-C3SecondSkillsFor([string]$Name, [int]$First, [int]$Target) {
  Invoke-C3LearnSecond $First $Target | Out-Null
  switch ($Name) {
    "Skill1" { Invoke-C3TorpedoProbe 2 22 10 }
    "Skill6" { Invoke-C3TorpedoProbe 6 20 9 -CheckGate }
    "Skill19" { Invoke-C3CannonReloadProbe }
    "Skill23" {
      $a = Wait-C3State @{ level = "2"; skills = "23,24"; maxHp = "720"; hp = "720" } "A" 6
      $ui = Wait-C3Client @{ level = "2"; skills = "23,24"; maxHp = "720"; hudMaxHp = "720" } 6
      Save-C3Data "reinforcement_24" ([ordered]@{
        skill = 24; level = $a.level; maxHpBefore = 550; maxHpAfter = $a.maxHp
        hp = $a.hp; hudMaxHp = $ui.hudMaxHp; baseHpAtLevel2 = 600; reinforcement = "20%"
      }) -Screenshot
    }
  }
}

function Wait-C3Notice([string]$Needle, [int]$Seconds = 7) {
  return Wait-C3Condition {
    $ui = Get-C3Client
    if ($ui.notice -ceq "none" -or -not $ui.notice.Contains($Needle)) { return $null }
    if ($ui.notice -notmatch '奖励已(到账|生效)：') { return $null }
    return $ui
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
  if ($before.chestActive -eq "true") {
    # 开局第 1 批建档即 active=true，不经过 arm_chest；直接以真实 PC 火炮命中。
    Assert-C3 ($batchBefore -eq 1) "仅首轮宝箱可直接 active，实际 batch=$batchBefore"
  } elseif ($before.chestActive -eq "false") {
    Invoke-C3Code server "return require('server.main').c3SkillProbe.arm_chest()" | Out-Null
    $before = Wait-C3Condition {
      $sample = Get-C3State "A"
      if ($sample.chestActive -ne "true" -or [int]$sample.chestBatch -ne ($batchBefore + 1)) { return $null }
      return $sample
    } "宝箱第 $($batchBefore + 1) 批由正式 chest_respawn 发布" 4
    Assert-C3 ($before.chestId -ne $oldChestId) "宝箱批次编号应变化，旧 $oldChestId"
  } else {
    throw "C3 宝箱状态异常 active=$($before.chestActive)"
  }
  Invoke-C3Code server "return require('server.main').contestProbe.roll('chest',$Roll)" | Out-Null
  Invoke-C3Code server "return require('server.main').contestProbe.island(true)" | Out-Null
  # island(true) 把 PC 摆到海岛另一侧射位；就位、炮装填与 HUD 冷却都归零后才点真实火炮。
  $ready = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Get-C3Client
    if ($a.dead -ne "false" -or $a.chestActive -ne "true" -or
        [math]::Abs((ConvertTo-C3Number $a.x) - 166.049) -gt 1 -or
        [math]::Abs((ConvertTo-C3Number $a.z) - 132.395) -gt 1) { return $null }
    if ((ConvertTo-C3Number $a.cannonRemain) -gt 0.05 -or (ConvertTo-C3Number $ui.hudCannonCd) -gt 0.05) { return $null }
    return @{ Server = $a; Client = $ui }
  } "宝箱 $Row 开炮前 PC 已到海岛射位且火炮装填就绪" 10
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
  # 同一轮客户端取样同时核对 HUD 冷却、确认播报与文案剩余时间，播报消失后不再补算通过。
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
    if ($ui.notice -ceq "none" -or -not $ui.notice.Contains($Needle) -or
        $ui.notice -notmatch '宝箱奖励已到账：') { return $null }
    return @{ Server = $sample; Client = $ui }
  } "宝箱 $Row 入账后主档、双端经验（本级与累计）一致，且客户端在确认播报有效期内取得 HUD" 5
  $ui = $settled.Client
  Assert-C3 ((ConvertTo-C3Number $ui.noticeRemain) -gt 0.05) "宝箱 $Row 播报应仍在显示，剩余 $($ui.noticeRemain)"
  Assert-C3 ((ConvertTo-C3Number $ui.hudCannonCd) -gt 0) "宝箱 $Row 播报有效期内 HUD 应显示火炮冷却，实际 $($ui.hudCannonCd)"
  Assert-C3 ($hit.pickupMoved -eq "nil") "宝箱不应携带迷航标志"
  $stepName = if ($Tag) { "chest_${Tag}_row$Row" } else { "chest_row$Row" }
  Save-C3Data $stepName ([ordered]@{
    row = $Row; roll = $Roll; pickup = $hit.pickupId; batch = $hit.chestBatch
    confirmed = $hit.pickupStatus; wallet = $settled.Server.dbBalance; diamonds = $settled.Server.diamonds
    xpQuarters = $settled.Server.xpQuarters; xp = $settled.Server.xp; xpToNext = $settled.Server.xpToNext
    totalXp = $settled.Server.totalXp; dbTotalXp = $settled.Server.dbTotalXp
    pickupXpQuarters = $hit.pickupXpQuarters
    notice = $ui.notice; noticeRemain = $ui.noticeRemain
    hudCannonReady = $ready.Client.hudCannonCd; hudCannonCd = $ui.hudCannonCd
    serverCannonRemain = $settled.Server.cannonRemain; salvoCooldown = $receipt.cooldownDelta
  })
  return $settled.Server
}

function Invoke-C3BottlePickup([string]$Actor, [int]$Roll, [int]$Row) {
  # 生效类播报带固定截止时刻；上一条未消失时排队会被直接丢弃，故先等 PC 提示区清空再触发真实接触。
  Wait-C3NoticeGone 6 | Out-Null
  $before = Get-C3State $Actor
  $beforeAt = ConvertTo-C3Number $before.pickupAt
  Invoke-C3Code server "return require('server.main').contestProbe.bottle('$Actor',$Roll)" | Out-Null
  $after = Wait-C3Condition {
    $sample = Get-C3State $Actor
    $at = ConvertTo-C3Number $sample.pickupAt
    if ($sample.pickupRow -ne [string]$Row -or $sample.pickupStatus -ne "confirmed" -or
        [double]::IsNaN($at) -or $at -le $beforeAt) { return $null }
    return $sample
  } "船体接触漂流瓶 roll=$Roll 应命中第 $Row 行且已生效" 4
  Assert-C3 ($after.pickupXpQuarters -ceq "nil" -or (Test-C3ValueEqual $after.pickupXpQuarters "0")) "漂流瓶第 $Row 行不携带经验"
  return $after
}

function Invoke-C3RewardsScenario([string]$InitialSkill) {
  $initial = Wait-C3State @{ dead = "false"; level = "1"; xpQuarters = "0"; wallet = "0"; diamonds = "0";
    dbBalance = "0"; dbLevel = "1" } "A" 6
  Save-C3Data "start" ([ordered]@{
    firstSkill = $InitialSkill; hp = $initial.hp; maxHp = $initial.maxHp; wallet = $initial.dbBalance
    diamonds = $initial.diamonds; xp = $initial.xp; isolation = $initial.scope
  })

  # 9 个宝箱行：每行用上行边界抽数，真实 PC 火炮命中；仅将已回收宝箱的 180 秒截止拨到下一帧。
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
    dead = "false"; level = "1"; xpQuarters = "300"; xp = "75"; dbBalance = "2500"
    diamonds = "350"; dbXpQuarters = "300"
  } "A" 3
  $uiChest = Wait-C3Client @{ hp = $afterChest.hp; balance = "2500"; diamonds = "350"; xp = "75" } 4
  Save-C3Data "chests_done" ([ordered]@{
    rows = "2..10"; wallet = $afterChest.dbBalance; diamonds = $afterChest.diamonds
    xp = $afterChest.xp; xpQuarters = $afterChest.xpQuarters; hudDiamonds = $uiChest.diamonds
  })

  $null = Invoke-C3Code server "return require('server.main').c3SkillProbe.stock_bottles(12)"
  Invoke-C3Code server "return require('server.main').contestProbe.duel()" | Out-Null
  $null = Set-C3Arena 120 89.35 60 270
  # bot 的朝向不用于拾瓶；拾瓶仅由船体扫过决定。
  Invoke-C3Code server "return require('server.main').c3SkillProbe.place('B',89.35,60,90)" | Out-Null
  Start-Sleep -Milliseconds 350

  $row11 = Invoke-C3BottlePickup "A" 25 11
  $ui11 = Wait-C3Notice "50_万贝里"
  Assert-C3 (Test-C3ValueEqual $row11.dbBalance "2550") "漂流瓶11行后主档贝里应为2550"
  Save-C3Data "bottle_row11" ([ordered]@{ row = 11; roll = 25; wallet = $row11.dbBalance; notice = $ui11.notice })
  $row12 = Invoke-C3BottlePickup "A" 40 12
  $ui12 = Wait-C3Notice "100_万贝里"
  Assert-C3 (Test-C3ValueEqual $row12.dbBalance "2650") "漂流瓶12行后主档贝里应为2650"
  Save-C3Data "bottle_row12" ([ordered]@{ row = 12; roll = 40; wallet = $row12.dbBalance; notice = $ui12.notice })

  # 用正式状态回写入口准备受伤状态。
  Invoke-C3Code server "return require('server.main').c3SkillProbe.hp('A',300)" | Out-Null
  $hurt = Wait-C3State @{ hp = "300" } "A" 3
  $heal = Invoke-C3BottlePickup "A" 70 15
  $expectedHealHp = 300 + 0.2 * (ConvertTo-C3Number $heal.maxHp)
  Assert-C3Close $heal.hp $expectedHealHp 0.001 "漂流瓶15行应回复最大生命的20%"
  $ui15 = Wait-C3Notice "生命符（回复_20%）"
  Save-C3Data "bottle_row15" ([ordered]@{
    row = 15; roll = 70; hpBefore = 300; hpAfter = $heal.hp; maxHp = $heal.maxHp
    heal = (ConvertTo-C3Number $heal.hp) - 300; notice = $ui15.notice
  })

  Invoke-C3Code server "return require('server.main').contestProbe.duel()" | Out-Null
  Start-Sleep -Milliseconds 400
  $storm = Invoke-C3BottlePickup "B" 80 16
  $slowed = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Get-C3Client
    $delta = (ConvertTo-C3Number $a.stormAt) - (ConvertTo-C3Number $storm.pickupAt)
    if ((ConvertTo-C3Number $a.stormRemain) -le 0 -or [math]::Abs($delta - 10) -gt 0.001 -or
        [math]::Abs((ConvertTo-C3Number $a.speedFactor) - 0.5) -gt 0.001 -or $ui.rainFx -ne "true") { return $null }
    return @{ A = $a; UI = $ui }
  } "漂流瓶16行大风暴使50米内甲减速50%并出现客户端雨效" 4
  Assert-C3 ($slowed.A.hp -ceq $heal.hp) "大风暴不应直接扣血"
  Save-C3Data "bottle_row16_storm" ([ordered]@{
    row = 16; roll = 80; caster = "B"; stormSeconds = (ConvertTo-C3Number $slowed.A.stormAt) - (ConvertTo-C3Number $storm.pickupAt)
    speedFactor = $slowed.A.speedFactor; rainFx = $slowed.UI.rainFx; rainRemaining = $slowed.A.rainRemain
    hp = $slowed.A.hp
  }) -Screenshot

  $boost = Invoke-C3BottlePickup "A" 60 14
  $boosted = Wait-C3Condition {
    $a = Get-C3State "A"
    $delta = (ConvertTo-C3Number $a.boostAt) - (ConvertTo-C3Number $boost.pickupAt)
    if ([math]::Abs($delta - 10) -gt 0.001 -or (ConvertTo-C3Number $a.boostRemain) -le 0) { return $null }
    if ((ConvertTo-C3Number $a.speedFactor) -le 0.5) { return $null }
    return $a
  } "漂流瓶14行加速符持续10秒并实际提高速度倍率" 4
  $ui14 = Wait-C3Notice "加速符（10_秒）"
  Save-C3Data "bottle_row14" ([ordered]@{
    row = 14; roll = 60; boostSeconds = (ConvertTo-C3Number $boosted.boostAt) - (ConvertTo-C3Number $boost.pickupAt)
    speedBefore = $slowed.A.speedFactor; speedAfter = $boosted.speedFactor; notice = $ui14.notice
  })

  $shield = Invoke-C3BottlePickup "A" 50 13
  $guarded = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Wait-C3Client @{ hudShield = "true" } 2
    $delta = (ConvertTo-C3Number $a.shieldAt) - (ConvertTo-C3Number $shield.pickupAt)
    if ([math]::Abs($delta - 10) -gt 0.001 -or (ConvertTo-C3Number $a.shieldRemain) -le 0 -or
        $ui.hudShield -ne "true") { return $null }
    return @{ A = $a; UI = $ui }
  } "漂流瓶13行护盾持续10秒并在客户端生效" 4
  $ui13 = Wait-C3Notice "无敌盾（10_秒）"
  $hpBeforeShot = $guarded.A.hp
  $fired = Invoke-C3Code server "return require('server.main').contestProbe.fire()"
  Assert-C3 ($fired -match ":salvo:") "护盾期间机器人真实开炮失败，实际 $fired"
  $blocked = Wait-C3Condition {
    $a = Get-C3State "A"
    if ((ConvertTo-C3Number $a.activeSalvos) -ne 0) { return $null }
    return $a
  } "护盾吸收机器人炮弹后区域清空" 5
  Assert-C3Close $blocked.hp $hpBeforeShot 0.001 "护盾期间受炮击不应掉血"
  Assert-C3 ((ConvertTo-C3Number $guarded.A.shieldRemain) -gt 0) "吸收炮弹时护盾尚未过期"
  Save-C3Data "bottle_row13" ([ordered]@{
    row = 13; roll = 50; shieldSeconds = (ConvertTo-C3Number $guarded.A.shieldAt) - (ConvertTo-C3Number $shield.pickupAt)
    hp = $blocked.hp; botSalvo = $fired; notice = $ui13.notice
  })

  $driftBefore = Get-C3State "A"
  Invoke-C3Code server "return require('server.main').contestProbe.drift(false)" | Out-Null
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
  } "漂流瓶17行迷航把甲实际移离原位且客户端同步服务端落点" 4
  $ui17 = Wait-C3Notice "迷航_·_已安全转移"
  Assert-C3 ((ConvertTo-C3Number $drifted.A.x) -ne (ConvertTo-C3Number $driftBefore.x)) "迷航应改变实际坐标"
  Save-C3Data "bottle_row17" ([ordered]@{
    row = 17; roll = 81; moved = $drifted.A.pickupMoved
    from = "$($driftBefore.x),$($driftBefore.z)"; to = "$($drifted.A.x),$($drifted.A.z)"
    client = "$($drifted.UI.x),$($drifted.UI.z)"; notice = $ui17.notice
  })

  Invoke-C3Code server "return require('server.main').contestProbe.duel()" | Out-Null
  Start-Sleep -Milliseconds 400
  $seal = Invoke-C3BottlePickup "A" 100 18
  $sealed = Wait-C3Condition {
    $a = Get-C3State "A"
    $ui = Get-C3Client
    $delta = (ConvertTo-C3Number $a.sealAt) - (ConvertTo-C3Number $seal.pickupAt)
    if ([math]::Abs($delta - 10) -gt 0.001 -or (ConvertTo-C3Number $a.sealRemain) -le 0) { return $null }
    if ((ConvertTo-C3Number $ui.hudCannonCd) -gt 0.05 -or (ConvertTo-C3Number $ui.hudTorpedoCd) -gt 0.05 -or
        (ConvertTo-C3Number $ui.hudSprintCd) -gt 0.05) { return $null }
    return @{ A = $a; UI = $ui }
  } "漂流瓶18行封印10秒且三类攻击控件初始可用" 4
  $ui18 = Wait-C3Notice "封印（禁攻_10_秒）"
  $denials = @()
  $countsBefore = @{
    cannon = @(Get-C3Receipts "cannon").Count; torpedo = @(Get-C3Receipts "torpedo").Count
    sprint = @(Get-C3Receipts "sprint").Count
  }
  foreach ($control in @("cannon", "torpedo", "sprint")) {
    $uiBefore = Get-C3Client
    $feedbackBefore = [int]$uiBefore.feedbackCount
    Send-C3Tap $script:c3Buttons["${control}_px"]
    $deniedReceipt = Wait-C3NewReceipt $control $countsBefore[$control] 3
    Assert-C3 ($deniedReceipt.accepted -eq "false" -and $deniedReceipt.reason -eq "sealed" -and
        $deniedReceipt.kind -eq $control -and $deniedReceipt.salvo -eq "nil") "封印中 $control 应由服务端拒绝且不出膛 $($deniedReceipt | ConvertTo-Json -Compress)"
    $denied = Wait-C3Condition {
      $ui = Get-C3Client
      if ([int]$ui.feedbackCount -le $feedbackBefore -or $ui.lastReason -ne "sealed") { return $null }
      return $ui
    } "封印中点击 $control 应被拒绝为 sealed" 3
    $denials += [ordered]@{ control = $control; reason = $denied.lastReason; toast = $denied.toast;
      accepted = $deniedReceipt.accepted; serverReason = $deniedReceipt.reason; seq = $deniedReceipt.seq }
    Assert-C3 (@(Get-C3Receipts $control).Count -eq ($countsBefore[$control] + 1)) "封印中 $control 只应产生一条被拒回执，实际 $((Get-C3Receipts $control).Count)"
  }
  $afterSeal = Get-C3State "A"
  Assert-C3 ((ConvertTo-C3Number $afterSeal.sealRemain) -gt 0) "封印不应在三次点按后提前结束"
  Assert-C3 ($afterSeal.hp -ceq $sealed.A.hp) "被封印的三种操作不应改变生命"
  Save-C3Data "bottle_row18_seal" ([ordered]@{
    row = 18; roll = 100; sealSeconds = (ConvertTo-C3Number $afterSeal.sealAt) - (ConvertTo-C3Number $seal.pickupAt)
    denied = @($denials | ForEach-Object { "$($_.control):$($_.reason)" }) -join ","; notice = $ui18.notice
    receipts = @($denials | ForEach-Object { "$($_.control):$($_.accepted):$($_.serverReason):#$($_.seq)" }) -join ","
  }) -Screenshot

  Invoke-C3Code server "return require('server.main').contestProbe.verify()" | Out-Null
  $persisted = Wait-C3Condition {
    $fresh = Invoke-C3Code server "return require('server.main').contestProbe.fresh"
    if ($fresh -eq "pending") { return $null }
    return $fresh
  } "等待主档落盘复核" 10
  $persistedA = @($persisted -split "\r?\n" | Where-Object { $_ -match "^A\s" })[0]
  Assert-C3 ($persistedA -match " balance=2650 " -and $persistedA -match " diamonds=350 " -and
      $persistedA -match " level=1 " -and $persistedA -match " xp=75(\.0+)? ") "最终持久主档与17行奖励累计不符：$persistedA"
  $finalUi = Wait-C3Client @{ balance = "2650"; diamonds = "350"; xp = "75"; level = "1" } 4
  Save-C3Data "rewards_final" ([ordered]@{
    rows = 17; chestRows = "2..10"; bottleRows = "11..18"; wallet = 2650; diamonds = 350
    xp = 75; level = 1; hudBalance = $finalUi.balance; hudDiamonds = $finalUi.diamonds
    persisted = ($persistedA -replace "\s+", " ").Trim()
  })
}

# 由 m0_smoke.ps1 在 PC 正常首选完成后点入。每局独立 Studio 隔离域，不操作编辑器或游戏进程。
function Invoke-C3Skills {
  $scenarioName = [string]$Scenario
  if ($script:c3SkillNames -notcontains $scenarioName) {
    throw "C3 未知场景 '$scenarioName'，支持：$($script:c3SkillNames -join ', ')"
  }
  $verified = $false
  $firstFailure = $null
  $cleanupFailure = $null
  $attachedContest = $false
  $attachedServerProbe = $false
  $attachedClientProbe = $false
  $expectedFirst = [string]$script:c3FirstSkills[$scenarioName]
  $secondText = [string]$script:c3SecondSkills[$scenarioName]
  $targetSecond = if ($secondText) { [int]$secondText } else { 0 }
  $script:c3EntryA = [string]$serverEntry
  $report.c3.passed = $false
  $report.phase = "c3_skills_$scenarioName"
  Save-Report
  try {
    $bootLine = Invoke-C3Code server @'
local m = require("server.main")
assert(m.runtime and m.profileBridge, "服务器运行时尚未就绪")
assert(m.c3SkillProbe == nil, "已有 c3SkillProbe，请先核对上一局是否清理完成")
assert(m.contestProbe == nil, "已有 m1_contest_probe，请使用新的隔离试玩")
local scope = m.profileBridge.isolation.testScope
assert(type(scope) == "string" and scope:match("^m1_contest_%w+$"), "需要 m1_contest_ 隔离域，实际 " .. tostring(scope))
local player, players, bots = nil, 0, 0
for _, actor in pairs(m.runtime.registry.sessionsByAccount) do
  if actor.actorKind == "player" then players = players + 1; player = actor
  else bots = bots + 1 end
end
assert(players == 1 and bots == 0 and player and player.voyageId and player.combat and player.combat.growth,
  string.format("需要单人 PC 且尚无机器人，实际 players=%d bots=%d", players, bots))
assert(not player.combat.death and player.state == "active", "PC 需在正常出船且存活状态")
local growth = player.combat.growth
local skills = {}
for i, id in ipairs(growth.skills or {}) do skills[i] = tostring(id) end
return table.concat({
  "C3_BOOT", "run=" .. tostring(m.runtime.banner.runId), "scope=" .. scope,
  "entry=" .. tostring(player.entryId), "voyage=" .. tostring(player.voyageId),
  "skills=" .. (#skills > 0 and table.concat(skills, ",") or "none"),
  "level=" .. tostring(growth.level),
  "xp=" .. tostring(growth.experience),
  "xpQuarters=" .. tostring(math.floor((growth.experience or 0) * 4 + 0.5)),
  "balance=" .. tostring(growth.balance),
}, " ")
'@
    $boot = Read-ProbeFields $bootLine "C3_BOOT"
    if ($boot.scope -notmatch '^m1_contest_%w+$') { throw "C3 隔离域不符：$($boot.scope)" }
    if ([string]$serverEntry -and $boot.entry -cne [string]$serverEntry) {
      throw "C3 服务端入场与主上下文不一致，预期 $serverEntry，实际 $($boot.entry)"
    }
    if ([string]$serverVoyage -and $boot.voyage -cne [string]$serverVoyage) {
      throw "C3 服务端航次与主上下文不一致，预期 $serverVoyage，实际 $($boot.voyage)"
    }
    Assert-C3 ($boot.level -eq "1" -and $boot.xpQuarters -eq "0" -and $boot.balance -eq "0") "C3 需要未获得经验和贝里的全新首选主档 $bootLine"
    if ($expectedFirst) {
      Assert-C3 ($boot.skills -ceq $expectedFirst) "场景 $scenarioName 要求正常首选 $expectedFirst，实际 $($boot.skills)"
    } else {
      Assert-C3 (@("1", "10", "23") -contains $boot.skills) "Rewards 局需 PC 已正常首选 1/10/23，实际 $($boot.skills)"
    }
    $script:c3Run = $boot.run

    # 复用已实机验证过的同域机器人、布位、强制抽数与拾取入口，不复制机器人实现。
    Read-DuelProbe server m1_contest_probe | Out-Null
    $attachedContest = $true
    $serverBoot = Read-ProbeFields (Read-DuelProbe server m1_skill_session_probe) "C3_SKILL"
    $script:c3EntryA = $serverBoot.entry
    $attachedServerProbe = $true
    $clientBoot = Read-ProbeFields (Read-DuelProbe client m1_skill_session_probe) "C3_SKILL"
    $attachedClientProbe = $true
    $script:c3Buttons = Read-ProbeFields (Read-DuelProbe client m1_weapon_probe) "M1_A3"
    Assert-C3 ($script:c3Buttons.entry -ceq $script:c3EntryA -and $script:c3Buttons.voyage -ceq $serverVoyage) "C3 武器控件绑定到旧船 $($script:c3Buttons.entry) $($script:c3Buttons.voyage)"
    foreach ($control in @("cannon_px", "torpedo_px", "sprint_px")) {
      Assert-C3 ($script:c3Buttons.ContainsKey($control)) "C3 缺少 $control 点按坐标"
    }
    $botBoot = Wait-C3State @{ present = "true"; dead = "false"; hull = "true"; skills = "10" } "B" 25
    $script:c3EntryB = $botBoot.entry
    $pcBoot = Wait-C3Condition {
      $sample = Get-C3Client
      $expectedSkills = if ($expectedFirst) { $expectedFirst } else { $boot.skills }
      if ($sample.dead -ne "false" -or $sample.skills -cne $expectedSkills -or $sample.pendingChoices -ne "0") { return $null }
      return $sample
    } "PC 客户端读到稳定的首选与可操控状态" 10
    Save-C3Data "ready" ([ordered]@{
      scope = $boot.scope; run = $boot.run; entry = $boot.entry; voyage = $boot.voyage
      firstSkill = $pcBoot.skills; hp = $pcBoot.hp; maxHp = $pcBoot.maxHp; botEntry = $botBoot.entry
    })

    if ($targetSecond -gt 0) {
      $prepared = Invoke-C3Code server "return require('server.main').c3SkillProbe.prepare($expectedFirst,$targetSecond)"
      if ($prepared -notmatch "^C3_PREPARE first=$expectedFirst target=$targetSecond ") { throw "C3 发牌准备回执异常 $prepared" }
    }
    switch ($scenarioName) {
      "Skill1" {
        Invoke-C3Ram
        Test-C3SecondSkillsFor "Skill1" 1 2
      }
      "Skill6" { Test-C3SecondSkillsFor "Skill6" 1 6 }
      "Skill10" {
        $repair = Invoke-C3RepairProbe 10 10 60 -FinishAllTicks
        Save-C3Data "repair_skill10" $repair -Screenshot
      }
      "Skill11" {
        Invoke-C3LearnSecond 10 11 | Out-Null
        $repair = Invoke-C3RepairProbe 11 15 60 -FinishAllTicks
        Save-C3Data "repair_skill11" $repair -Screenshot
      }
      "Skill15" {
        Invoke-C3LearnSecond 10 15 | Out-Null
        $repair = Invoke-C3RepairProbe 15 10 53
        Save-C3Data "repair_skill15" $repair -Screenshot
      }
      "Skill19" {
        Test-C3SecondSkillsFor "Skill19" 1 19
        # 2 级另跑两条第 9 行真开箱：每箱 150 quarters=37.5 经验，累积 300 quarters=75/150，含 1 级已升门槛共 175。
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
        Save-C3Data "xp_level2_two_quarters" ([ordered]@{
          level = $secondXp.level; afterFirst = "37.5/150"; afterSecond = "75/150"
          firstQuarters = $firstXp.xpQuarters; secondQuarters = $secondXp.xpQuarters
          totalXp = $secondXp.totalXp; dbTotalXp = $secondXp.dbTotalXp
        })
      }
      "Skill23" {
        $a = Wait-C3State @{ dead = "false"; level = "1"; skills = "23"; maxHp = "550"; hp = "550" } "A" 6
        $ui = Wait-C3Client @{ skills = "23"; maxHp = "550"; hudMaxHp = "550"; hudHp = "550" } 6
        Save-C3Data "reinforcement_23" ([ordered]@{
          skill = 23; level = $a.level; baseHp = 500; maxHp = $a.maxHp; hp = $a.hp
          hudMaxHp = $ui.hudMaxHp; reinforcement = "10%"
        }) -Screenshot
        Test-C3SecondSkillsFor "Skill23" 23 24
      }
      "Rewards" { Invoke-C3RewardsScenario $boot.skills }
    }
    $report.phase = "c3_skills_${scenarioName}_verified"
    $verified = $true
  } catch {
    $firstFailure = $_
  } finally {
    try {
      $status = Get-EditorStatus
      if ($status.in_game_runtime -and $status.play_session -ceq $report.play_session) {
        if ($attachedClientProbe) {
          $clientClean = Invoke-C3Code client @'
local m = require("client.main")
if m.c3SkillProbe then m.c3SkillProbe.stop() end
if m.weaponProbe and type(m.weaponProbe.stop) == "function" then m.weaponProbe.stop() end
return "C3_CLIENT_CLEAN"
'@
          if ($clientClean -ne "C3_CLIENT_CLEAN") { throw "C3 客户端探针未确认停止：$clientClean" }
        }
        if ($attachedContest) {
          $stopped = $false
          $lastStop = ""
          for ($attempt = 0; $attempt -lt 100; $attempt++) {
            $lastStop = Invoke-C3Code server @'
local m = require("server.main")
if m.c3SkillProbe then m.c3SkillProbe.stop() end
local p = m.contestProbe
if not p then return "absent" end
return p.stop()
'@
            if ($lastStop -eq "absent" -or $lastStop -match "(?:^|\s)clean=true(?:\s|$)") { $stopped = $true; break }
            Start-Sleep -Milliseconds 180
          }
          if (-not $stopped) { throw "C3 探针或机器人未清理完成，实际 $lastStop" }
        } elseif ($attachedServerProbe) {
          Invoke-C3Code server "local m=require('server.main'); if m.c3SkillProbe then m.c3SkillProbe.stop() end; return 'C3_SERVER_CLEAN'" | Out-Null
        }
      }
    } catch {
      $cleanupFailure = $_
    }
  }
  if ($firstFailure) { throw $firstFailure }
  if ($cleanupFailure) { throw $cleanupFailure }
  if (-not $verified) { throw "C3 场景 $scenarioName 未完成实机断言" }
  $report.c3.passed = $true
  $report.phase = "c3_skills_${scenarioName}_passed"
  Save-Report
}
