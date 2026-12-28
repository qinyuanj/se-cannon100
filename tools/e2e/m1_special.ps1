
function Assert-C3([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}

function Test-C3Expected($Fields, [hashtable]$Expected) {
  foreach ($key in $Expected.Keys) {
    $want = $Expected[$key]
    $got = $Fields[$key]
    if ($null -eq $got) { return "$key 缺失，预期 $want" }
    if ($want -is [double] -or $want -is [int] -or $want -is [long]) {
      $num = 0.0
      if (-not [double]::TryParse([string]$got, [ref]$num) -or [math]::Abs($num - [double]$want) -gt 0.001) {
        return "$key 预期 $want，实测 $got"
      }
    } elseif ($want -is [regex]) {
      if ([string]$got -cnotmatch $want) { return "$key 预期匹配 $($want.ToString())，实测 $got" }
    } elseif ([string]$got -cne [string]$want) {
      return "$key 预期 $want，实测 $got"
    }
  }
  return $null
}

function Assert-C3Fields($Fields, [hashtable]$Expected, [string]$Label) {
  $bad = Test-C3Expected $Fields $Expected
  if ($bad) {
    $detail = ($Fields | ConvertTo-Json -Depth 6 -Compress)
    throw "$Label 不符：$bad；实际为 $detail"
  }
}

function Read-C3Contest([string]$Side) {
  if ($Side -eq "PC") {
    $line = Invoke-DuelCode client "return require('client.main').contestProbe.read()"
  } else {
    $line = Invoke-DuelCode server "return require('server.main').contestProbe.read('$Side')"
  }
  $fields = Read-ProbeFields $line "M1_CONTEST"
  $fields["_line"] = $line
  return $fields
}

function Wait-C3Contest([string]$Side, [hashtable]$Expected, [string]$Reason, [int]$Seconds = 20) {
  $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
  do {
    $current = Read-C3Contest $Side
    $mismatch = Test-C3Expected $current $Expected
    if (-not $mismatch) { return $current }
    Start-Sleep -Milliseconds 200
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "$Reason 超时（$mismatch），最后回执 $($current._line)"
}

function Read-C3Preflight {
  $line = Invoke-DuelCode server @'
local m = require("server.main")
local r = m.runtime
local player
for _, s in pairs(r.registry.sessionsByAccount) do
  if s.actorKind == "player" then player = s end
end
assert(player and player.combat and player.voyageId, "玩家尚未建船")
return table.concat({
  "M1_C3_PREFLIGHT", "scope=" .. tostring(m.profileBridge.isolation.testScope),
  "run=" .. r.banner.runId, "entry=" .. tostring(player.entryId),
  "voyage=" .. tostring(player.voyageId), "account=" .. tostring(player.accountKey),
  "hp=" .. tostring(player.combat.hp), "ammo=" .. tostring(player.combat.ammoId),
  "skills=" .. table.concat(player.combat.growth.skills, ","),
  "serverTime=" .. game:GetService("World"):GetServerTime(),
}, " ")
'@
  return Read-ProbeFields $line "M1_C3_PREFLIGHT"
}

function Read-C3Profiles([AllowEmptyString()][string]$BotAccount = "bot_contest") {
  Assert-C3 ($BotAccount -match '^$|^[a-zA-Z0-9_]+$') "机器人账号格式异常 $BotAccount"
  $lua = @'
local m = require("server.main")
local r = m.runtime
r._c3ProfileResult = nil
local store = m.profileStore
local function statusOf(rec)
  if not rec then return "none" end
  return table.concat({ rec.deathId, rec.status, rec.beri or "-", rec.xpQuarters or "-" }, "/")
end
local targets = {}
for _, s in pairs(r.registry.sessionsByAccount) do
  if s.actorKind == "player" then targets[#targets + 1] = { label = "A", accountKey = s.accountKey, actorKind = s.actorKind } end
end
assert(#targets == 1, "需要且仅需要一名 PC 玩家")
local botName = "__BOT_ACCOUNT__"
if botName ~= "" then
  local live = r.registry.sessionsByAccount[botName]
  targets[#targets + 1] = { label = "B", accountKey = botName, actorKind = live and live.actorKind or "local_bot" }
end
game:GetService("Task"):Spawn(function()
  local lines = {}
  for _, t in ipairs(targets) do
    local result = store:read_account_profile({ accountKey = t.accountKey, actorKind = t.actorKind })
    local f = { t.label }
    local function add(k, v) f[#f + 1] = k .. "=" .. tostring(v) end
    if result.ok and result.record then
      local p = result.record
      local rec = p.reconciliation
      local inc, out = rec.incomingKills, rec.outgoingDeaths
      local last = p.deathHistory[#p.deathHistory]
      local pd = p.pendingDeath
      local sp = p.revivalSpawn
      add("found", true)
      add("revision", p.revision)
      add("balance", p.wallet.beriBalance)
      add("diamonds", p.wallet.diamondBalance)
      add("level", p.growth.level)
      add("xp", p.growth.xpQuarters / 4)
      add("skills", #p.growth.skills > 0 and table.concat(p.growth.skills, ",") or "none")
      add("ammo", p.equipment.ammoId)
      add("owned", #p.equipment.owned > 0 and table.concat(p.equipment.owned, ",") or "none")
      add("incoming", statusOf(inc[#inc]))
      add("outgoing", statusOf(out[#out]))
      add("inCount", #inc)
      add("outCount", #out)
      add("history", #p.deathHistory)
      add("pending", pd and pd.deathId or "nil")
      add("offline", tostring(pd and pd.pauseReasons and pd.pauseReasons.offline == true))
      add("route", last and last.settlementMode or "nil")
      add("lastDeath", last and last.deathId or "nil")
      add("shieldDuration", sp and sp.spawnedConfirmed and sp.shieldUntilSeconds - sp.firstSpawnAtSeconds or "nil")
    else
      add("found", false)
      add("error", tostring(result.reason or "missing"))
    end
    lines[#lines + 1] = table.concat(f, " ")
  end
  r._c3ProfileResult = table.concat(lines, "\n")
end)
return "started"
'@.Replace("__BOT_ACCOUNT__", $BotAccount)
  Invoke-DuelCode server $lua | Out-Null
  $raw = Wait-Duel {
    $value = Invoke-DuelCode server "return require('server.main').runtime._c3ProfileResult or 'pending'"
    if ($value -ne "pending") { return $value }
  } "持久化主档回读超时（A/B）" 20
  $rows = @{}
  foreach ($row in ($raw -split "`r?`n")) {
    if ($row.StartsWith("A ")) { $rows.A = Read-ProbeFields $row "A" }
    elseif ($row.StartsWith("B ")) { $rows.B = Read-ProbeFields $row "B" }
  }
  Assert-C3 ($null -ne $rows.A) "缺少甲持久化主档回执 $raw"
  if ($BotAccount -ne "") { Assert-C3 ($null -ne $rows.B) "缺少乙持久化主档回执 $raw" }
  $rows.A["_line"] = $raw
  $rows["_raw"] = $raw
  return $rows
}

function Wait-C3Profiles([string]$BotAccount, [hashtable]$ExpectedA, [hashtable]$ExpectedB, [string]$Reason, [int]$Seconds = 25) {
  $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
  $last = ""
  do {
    $profiles = Read-C3Profiles $BotAccount
    $badA = Test-C3Expected $profiles.A $ExpectedA
    $badB = if ($ExpectedB -and $profiles.B) { Test-C3Expected $profiles.B $ExpectedB } elseif ($ExpectedB) { "缺 B 档" } else { $null }
    if (-not $badA -and -not $badB) { return $profiles }
    $last = "$badA $badB"
    Start-Sleep -Milliseconds 400
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "$Reason 超时（$last），最后主档为`n$($profiles._raw)"
}

function Read-C3ClientState {
  $line = Invoke-DuelCode client @'
local m = require("client.main")
local s = m.runtime.syncState
local p = s.currentSnapshot
local c = p and p.combat
local g = c and c.growth
local view = m.shopPanel and m.shopPanel:get_ammo_shop_state()
local owned = view and view.ownedAmmo or {}
local parts = {}
for _, id in ipairs(owned) do parts[#parts + 1] = tostring(id) end
return table.concat({
  "M1_C3_CLIENT", "entry=" .. tostring(p and p.entryId), "voyage=" .. tostring(p and p.voyageId),
  "hp=" .. tostring(c and c.hp), "maxHp=" .. tostring(c and c.maxHp),
  "death=" .. tostring(c and c.death and c.death.id), "ammo=" .. tostring(c and c.ammoId),
  "wallet=" .. tostring(g and g.balance), "skills=" .. tostring(g and table.concat(g.skills, ",") or ""),
  "level=" .. tostring(g and g.level), "controllable=" .. tostring(p and p.controllable),
  "hull=" .. tostring(m.shipPresentation:get_bound_ship_unit() ~= nil),
  "subscribed=" .. tostring(s.area.subscribed),
  "shopOpen=" .. tostring(view and view.open), "shopBalance=" .. tostring(view and view.balance),
  "shopAmmo=" .. tostring(view and view.ammoId), "shopOwned=" .. (#parts > 0 and table.concat(parts, ",") or "none"),
}, " ")
'@
  return Read-ProbeFields $line "M1_C3_CLIENT"
}

function Read-C3Shop {
  $s = Read-ProbeFields (Invoke-DuelCode client "return require('client.main').shopProbe.read()") "M1_SHOP"
  $s["_line"] = ($s | ConvertTo-Json -Compress)
  return $s
}

function Invoke-C3CleanupStep([scriptblock]$Action, [string]$Label) {
  try { & $Action | Out-Null } catch {
    $report.c3.cleanupError = "$($report.c3.cleanupError) $Label $_".Trim()
  }
}

function Stop-C3ContestProbes([bool]$ServerContest) {
  $status = Get-EditorStatus
  if (-not $status.in_game_runtime -or $status.play_session -cne $script:C3PlaySession) { return }
  Invoke-C3CleanupStep {
    Invoke-DuelCode server @'
local m = require("server.main")
if m.mutualProbe then m.mutualProbe.stop() end
if m.joinProbe then m.joinProbe.stop() end
local r = m.runtime
r._c3ProfileResult = nil
return "probes_stopped"
'@
  } "停止服务端互杀与入场探针"
  Invoke-C3CleanupStep {
    Invoke-DuelCode client @'
local m = require("client.main")
for _, name in ipairs({ "contestProbe", "shopProbe", "combatProbe", "weaponProbe" }) do
  if m[name] then m[name].stop() end
end
if m.joinProbe then m.joinProbe.stop() end
return "client_stopped"
'@
  } "停止客户端探针"
  if ($Scenario -eq "Join") {
    Invoke-C3CleanupStep {
      Invoke-DuelCode server "require('server.main').botRunner:stop() return 'stopped'" | Out-Null
      Wait-Duel {
        $line = Invoke-DuelCode server @'
local m = require("server.main")
local registry = m.runtime.registry
if registry.occupiedCapacity == 1 and #m.shipBody:list_ship_poses() == 1
  and not registry.sessionsByAccount.bot_auto_1 and not m.profileStore:get_active_lease("bot_auto_1") then
  return "clean"
end
return "waiting"
'@
        if ($line -eq "clean") { return $line }
      } "回收自主机器人" 25 | Out-Null
    } "回收自主机器人"
  }
  if ($ServerContest) {
    Invoke-C3CleanupStep {
      Invoke-DuelCode server "local p=require('server.main').contestProbe if p then p.interrupt() end return 'resumed'" | Out-Null
      Wait-Duel {
        $line = Invoke-DuelCode server "local p=require('server.main').contestProbe if not p then return 'cleaned' end local r=p.stop() if p.clean or (require('server.main').contestProbe == nil) then return 'cleaned' end return r"
        if ($line -eq "cleaned" -or $line -match "clean=true") { return $line }
      } "回收争夺探针与机器人乙" 25 | Out-Null
    } "回收服务端争夺探针"
  }
}

function Wait-C3Pose([string]$Side, [double]$X, [double]$Z, [double]$Heading, [string]$Reason, [double]$Tolerance = 0.15) {
  $deadline = [DateTime]::UtcNow.AddSeconds(20)
  $last = ""
  do {
    $state = Read-C3Contest $Side
    $last = $state._line
    if ($state.hull -eq "true" -and $state.moving -ceq "false") {
      $dx = [math]::Abs([double]$state.x - $X)
      $dz = [math]::Abs([double]$state.z - $Z)
      $headingDelta = [math]::Abs(((([double]$state.heading - $Heading) % 360) + 540) % 360 - 180)
      if ($dx -le $Tolerance -and $dz -le $Tolerance -and $headingDelta -le 2.0) { return $state }
    }
    Start-Sleep -Milliseconds 200
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "$Reason 超时：预期($X,$Z,朝$Heading)，最后 $last"
}

function Wait-C3WeaponReady([string]$Side, [string]$Weapon, [int]$Seconds = 20) {
  return Wait-Duel {
    $state = Read-C3Contest $Side
    $readyAt = $state[$Weapon]
    if ($readyAt -eq "nil" -or [double]$state.time -ge [double]$readyAt + 0.05) { return $state }
  } "$Side $Weapon 装填" $Seconds
}

function Get-C3BotSalvo([string]$Weapon) {
  $salvo = Invoke-DuelCode server "return require('server.main').contestProbe.fire('$Weapon')"
  if ($salvo -notmatch ':salvo:') { throw "机器人 $Weapon 未受理：$salvo" }
  return $salvo
}

function Invoke-C3BotAction([string]$Action, [switch]$Replay) {
  $member = if ($Replay) { "replay_bot_action('$Action')" } else { "bot_action('$Action')" }
  $line = Invoke-DuelCode server "return require('server.main').contestProbe.$member"
  $fields = Read-ProbeFields $line M1_BOT_ACTION
  Assert-C3 ($fields.action -ceq $Action) "机器人 $Action 回执动作不符：$line"
  if ($fields.result -cne "pending") {
    Assert-C3 ($fields.accepted -eq "true" -and $fields.result -cin @("receipt", "replay")) `
      "机器人 $Action 被拒绝：$line"
  }
  return $fields
}

function Wait-C3Mutation([string]$Side, [string]$Step, [string]$Status, [int]$Seconds = 15) {
  $pattern = "^(?:$([regex]::Escape($Side))) $([regex]::Escape($Step)) \S+ $([regex]::Escape($Status)) "
  return Wait-Duel {
    $writes = Invoke-DuelCode server "return require('server.main').contestProbe.writes()"
    $hit = @($writes -split "`r?`n" | Where-Object { $_ -match $pattern })
    if ($hit.Count -gt 0) { return $hit[-1] }
  } "$Side $Step $Status 写入回执" $Seconds
}

function Wait-C3BottlePickup([string]$Side, [int]$Row, [int]$Balance, [string]$Reason) {
  return Wait-Duel {
    $state = Read-C3Contest $Side
    if ($state.status -ceq "confirmed" -and [int]$state.row -eq $Row -and
        [double]$state.balance -eq $Balance -and [double]$state.wallet -eq $Balance) { return $state }
  } $Reason 15
}

function Confirm-C3InFlightAmmo($Revived, $Bot) {
  Move-C3Ship A 120 60 90
  Move-C3Ship B 145 60 270
  Wait-C3Pose B 145 60 270 "切弹靶船 25 米射位" | Out-Null
  Invoke-DuelCode client "game:GetService('CameraService').LiveCamera.Yaw = 90 return 'facing'" | Out-Null
  $buttons = Read-ProbeFields (Read-DuelProbe client m1_weapon_probe) M1_A3
  Assert-C3 ($buttons.voyage -ceq $Revived.voyage -and $buttons.grape_px -and $buttons.solid_px) "复活后弹位与航次不符"
  Read-DuelProbe client m1_combat_probe | Out-Null
  Send-WeaponTouch grape tap $buttons.grape_px
  Wait-C3Contest A @{ voyage = $Revived.voyage; ammo = 1; salvos = 0 } "霰弹就绪" | Out-Null
  Wait-C3Contest PC @{ ammo = 1; wallet = 50 } "客户端切换霰弹" | Out-Null
  Wait-C3WeaponReady A cannon 10 | Out-Null
  Invoke-DuelCode server "return require('server.main').contestProbe.watch_switch()" | Out-Null
  Send-WeaponTouch cannon tap $buttons.cannon_px
  Send-WeaponTouch solid tap $buttons.solid_px
  $line = Wait-Duel {
    $sample = Invoke-DuelCode server "return require('server.main').contestProbe.ammoSwitch"
    if ($sample -ne "waiting") { return $sample }
  } "未收到切弹回执"
  if ($line -eq "missed") { throw "切换实心弹时旧齐射已结束" }
  $switch = Read-ProbeFields $line M1_SWITCH
  Assert-C3Fields $switch @{ ammo = "grape"; current = 2; damage = 40; count = 3; hp = 500 } "切换时的在途霰弹"
  Assert-C3 ([double]$switch.switched -gt [double]$switch.fired -and
      [math]::Abs([double]$switch.ready - [double]$switch.fired - 6) -lt 0.001) "切弹改变了齐射装填 $line"
  $target = Wait-C3Contest B @{ voyage = $Bot.voyage; hp = 380; salvos = 0 } "25 米霰弹三发原伤害"
  $frame = Wait-Duel {
    $view = Invoke-DuelCode client "return require('client.main').combatProbe.read()"
    if (Test-DuelShipHp $view $Bot.voyage 380) { return $view }
  } "客户端未收到切弹后的生命值"
  $hits = @($frame -split "\r?\n" | Where-Object { $_.StartsWith("salvo=$($switch.id) index=") })
  Assert-C3 ((Test-DuelHit ($hits -join "`n") $Bot.voyage 1 460 "3") -and
      (Test-DuelHit ($hits -join "`n") $Bot.voyage 2 420 "3") -and
      (Test-DuelHit ($hits -join "`n") $Bot.voyage 3 380 "3")) "切弹后缺少原齐射三枚霰弹命中回执 $frame"
  $pc = Wait-C3Contest PC @{ ammo = 2; wallet = 50 } "客户端应保留实心弹与余额"
  Save-C3Step "shop_switch_in_flight" ([ordered]@{
    switch = $switch; hits = $hits; targetHp = $target.hp; ammo = $pc.ammo
  })
}

function Invoke-C3Shop {
  Read-DuelProbe client m1_shop_probe | Out-Null
  Read-DuelProbe client m1_contest_probe | Out-Null
  Read-DuelProbe server m1_contest_probe | Out-Null
  $b = Wait-C3Contest B @{ chosen = "10"; hull = "true"; hp = 500 } "乙机器人入场并首选 10" 30
  Assert-C3 ($b.scope -ceq $TestScope) "乙与甲的隔离域不符 $($b.scope)"
  $init = Wait-C3Contest A @{ chosen = "10"; level = 1; hp = 500; ammo = 1; wallet = 0; balance = 0; history = 0; death = "nil" } "甲初始隔离档"
  Assert-C3 ($init.entry -ceq $script:C3Entry -and $init.voyage -ceq $script:C3Voyage) "首包与当前船不一致 $($init._line)"

  Start-C3Helm -Bottles '150,90;130,75'
  Collect-C3Bottle A 30 150 90 270
  $bottle12 = Wait-C3BottlePickup A 12 100 "甲拾取 100 万贝里漂流瓶"
  Wait-C3Profiles "bot_contest" @{ balance = 100 } $null "甲首瓶余额落盘" 20 | Out-Null
  Collect-C3Bottle A 20 130 75 270
  $bottle11 = Wait-C3BottlePickup A 11 150 "甲拾取 50 万贝里漂流瓶"
  $profFunded = Wait-C3Profiles "bot_contest" @{ balance = 150 } $null "甲漂流瓶本金落盘" 20
  Assert-C3 (($profFunded.A.owned -split ',') -notcontains "2") "购弹前持久档已意外持有实心弹 $($profFunded._raw)"

  Move-C3Ship A 120 60 90
  Move-C3Ship B 150.65 60 270
  $aPose = Wait-C3Pose A 120 60 90 "甲 30.65 米挨打位"
  $bPose = Wait-C3Pose B 150.65 60 270 "乙 30.65 米射击位"
  $distance = [math]::Sqrt(([double]$bPose.x - [double]$aPose.x) * ([double]$bPose.x - [double]$aPose.x) +
      ([double]$bPose.z - [double]$aPose.z) * ([double]$bPose.z - [double]$aPose.z))
  Assert-C3 ([math]::Abs($distance - 30.65) -le 0.2) "购物阵亡射位不是 30.65 米：$distance"
  Invoke-DuelCode client "game:GetService('CameraService').LiveCamera.Yaw = 90 return 'facing'" | Out-Null
  $remembered = Invoke-DuelCode client "return require('client.main').contestProbe.remember()"
  Assert-C3 ($remembered -ceq $script:C3Voyage) "留存旧船航次不符 $remembered"

  $salvos = @()
  $salvos += Get-C3BotSalvo cannon
  Wait-C3Contest A @{ hp = 420; death = "nil" } "乙首轮霰弹两发命中" 20 | Out-Null
  $salvos += Get-C3BotSalvo torpedo
  Wait-C3Contest A @{ hp = 320; death = "nil" } "乙首枚鱼雷命中" 20 | Out-Null
  Wait-C3WeaponReady B cannon 15 | Out-Null
  $salvos += Get-C3BotSalvo cannon
  Wait-C3Contest A @{ hp = 240; death = "nil" } "乙第二轮霰弹命中" 20 | Out-Null
  Wait-C3WeaponReady B torpedo 20 | Out-Null
  $salvos += Get-C3BotSalvo torpedo
  Wait-C3Contest A @{ hp = 140; death = "nil" } "乙第二枚鱼雷命中" 20 | Out-Null
  Wait-C3WeaponReady B cannon 15 | Out-Null
  $salvos += Get-C3BotSalvo cannon
  Wait-C3Contest A @{ hp = 60; death = "nil" } "乙第三轮霰弹命中" 20 | Out-Null
  Wait-C3WeaponReady B cannon 15 | Out-Null
  $salvos += Get-C3BotSalvo cannon
  $dead = Wait-C3Contest A @{ hp = 0; death = [regex]'.+' } "甲被乙击沉" 20
  $dead = Wait-C3Contest A @{ hull = "false" } "甲船体已回收" 15
  $salvo = $salvos[-1]
  $deathId = $dead.death
  $pcDead = Wait-C3Contest PC @{ death = $deathId; hp = 0 } "客户端同步甲阵亡" 15
  Save-C3Step "shop_dead" ([ordered]@{
    deathId = $deathId; salvo = $salvo; oldVoyage = $script:C3Voyage
    salvos = $salvos; bottleRows = @([int]$bottle12.row, [int]$bottle11.row); startingHp = 500
    range = $distance; serverHp = [double]$dead.hp; clientHp = [double]$pcDead.hp; wallet = [double]$dead.wallet
  })

  $rev = Wait-Duel {
    $p = Read-ProbeFields (Read-DuelProbe client m1_progression_probe) "M1_PROGRESS"
    if ($p.revivalShop_px -and $p.revivalShop_px -notmatch '^none') { return $p }
  } "阵亡面板缺少正式商店按钮" 12
  Send-WeaponTouch shop tap $rev.revivalShop_px
  $shop = Wait-Duel {
    $s = Read-C3Shop
    if ($s.open -eq "true" -and $s.dead -eq "true" -and $s.balance -eq "150" -and $s.pendingBuy -eq "none") { return $s }
  } "阵亡商店未打开或初始余额非 150" 15
  $paused = Wait-C3Contest A @{ paused = "true"; death = $deathId } "开店暂停阵亡倒计时" 12
  $lastSec = Wait-C3Contest A @{ paused = "true"; remaining = 1; balance = 150 } "倒计时停在最后 1 秒" 25
  Assert-C3 ([double]$lastSec.remaining -eq 1) "暂停后剩余时间不为 1 秒：$($lastSec.remaining)"

  Send-WeaponTouch buy2 tap $shop.buy2_px
  $bought = Wait-Duel {
    $s = Read-C3Shop
    $owned = @($s.owned -split ',')
    if ($s.balance -eq "50" -and $s.pendingBuy -eq "none" -and $s.lastReceipt -like 'purchase_ammo:true:*' -and
        $owned.Count -eq 2 -and $owned -contains "1" -and $owned -contains "2") { return $s }
  } "末秒购买实心弹未成交" 12
  $buyOp = Invoke-DuelCode client "return require('client.main').shopProbe.lastPurchase.operationId"
  Assert-C3 (-not [string]::IsNullOrWhiteSpace($buyOp) -and $bought.confirmed -ceq "2@$buyOp" -and
      $bought.lastIntent -ceq "purchase_ammo:2:$buyOp") `
    "购买回执与操作号不一致 op=$buyOp confirmed=$($bought.confirmed) lastIntent=$($bought.lastIntent) receipt=$($bought.lastReceipt)"
  $profBought = Wait-C3Profiles "bot_contest" @{ balance = 50; ammo = 1 } $null "购买主档落盘" 15
  Assert-C3 (($profBought.A.owned -split ',') -contains "2") "购买后持久档未持有实心弹 $($profBought._raw)"
  $revBeforeReplay = [int]$profBought.A.revision
  $replayOp = Invoke-DuelCode client "return require('client.main').contestProbe.replay_purchase()"
  Assert-C3 ($replayOp -ceq $buyOp) "重发购买操作号改变 $replayOp != $buyOp"
  Wait-C3Mutation A ammo_purchase replay 12 | Out-Null
  Start-Sleep -Milliseconds 200
  $afterReplay = Read-C3Shop
  $profReplay = Read-C3Profiles "bot_contest"
  Assert-C3 ([double]$afterReplay.balance -eq 50 -and ($afterReplay.owned -split ',').Count -eq 2 -and
      [double]$profReplay.A.balance -eq 50 -and [int]$profReplay.A.revision -eq $revBeforeReplay) `
    "同号重发导致重复扣款或修订号变化 op=$replayOp rev=$($profReplay.A.revision) shop=$($afterReplay.balance)"

  Send-WeaponTouch switch2 tap $afterReplay.switch2_px
  $switched = Wait-Duel {
    $s = Read-C3Shop
    $c = Read-C3Contest A
    if ($s.ammoId -eq "2" -and $c.ammo -eq "2" -and $s.balance -eq "50" -and $c.paused -eq "true" -and
        [double]$c.remaining -le 1.001) { return @{ shop = $s; a = $c } }
  } "切弹后商店未停在最后 1 秒" 12
  Save-C3Step "shop_replay_paused" ([ordered]@{
    buyOp = $buyOp; replayOp = $replayOp; revision = [int]$profReplay.A.revision
    balance = 50; remaining = [double]$switched.a.remaining; paused = $switched.a.paused; ammo = 2; owned = $switched.shop.owned
  })

  Send-WeaponTouch close tap $switched.shop.close_px
  Wait-Duel {
    $s = Read-C3Shop
    $c = Read-C3Contest A
    if ($s.open -eq "false" -and ($c.paused -eq "false" -or $c.death -eq "nil")) { return $true }
  } "关店后未恢复剩余倒计时" 12 | Out-Null
  $revived = Wait-C3Contest A @{
    death = "nil"; hull = "true"; hp = 500; ammo = 2; wallet = 50; balance = 50; history = 1
    route = "normal"; lastDeath = $deathId; shieldDuration = 5
  } "关店后未完成普通复活与护盾确认" 30
  Assert-C3 ($revived.voyage -cne $script:C3Voyage) "复活后仍沿用旧航次"
  $profFinal = Wait-C3Profiles "bot_contest" @{
    balance = 50; ammo = 2; history = 1; pending = "nil"; lastDeath = $deathId; route = "normal"; skills = "10"
  } $null "复活后持久化主档不符" 20
  Assert-C3 ([int]$profFinal.A.outCount -eq 1 -and $profFinal.A.outgoing -ceq "$deathId/confirmed/60/200") `
    "甲持久档结算阵亡记录异常 $($profFinal._raw)"
  $pc = Wait-C3Contest PC @{ death = "nil"; ammo = 2; wallet = 50; hp = 500 } "客户端同步复活后装配与余额"
  $cs = Read-C3ClientState
  Assert-C3 ($cs.voyage -ceq $revived.voyage -and [double]$cs.shopAmmo -eq 2 -and [double]$cs.shopBalance -eq 50) `
    "客户端首包或商店视图与主档不一致 $($cs | ConvertTo-Json -Compress)"
  Save-C3Step "shop_revived" ([ordered]@{
    deathId = $deathId; previousVoyage = $remembered; newVoyage = $revived.voyage; revision = [int]$profFinal.A.revision
    serverWallet = [double]$revived.wallet; clientWallet = [double]$pc.wallet; ammo = [int]$revived.ammo
    history = [int]$profFinal.A.history; route = $profFinal.A.route; shieldDuration = [double]$revived.shieldDuration
  })
  Confirm-C3InFlightAmmo $revived $b
}

function Invoke-C3ShopBack {
  $serverProgress = Read-ProbeFields (Read-DuelProbe server m1_progression_probe) "M1_PROGRESS"
  Assert-C3Fields $serverProgress @{
    entry = $serverEntry; voyage = $serverVoyage; level = 1; skills = "10"; dbSkills = "10"
    balance = 50; dbBalance = 50; ammo = 2; dbAmmo = 2; shipExists = "true"
    hp = 500; history = 1; route = "normal"; write = "nil"
  } "重进服务端会话与主档"
  Assert-C3 ($serverProgress.lastDeath -ne "nil" -and $serverProgress.shieldDuration -ne "nil" -and
      $serverProgress.shieldDuration -ne "false") "重进缺少原阵亡记录或护盾未确认 $($serverProgress | ConvertTo-Json -Compress)"
  Assert-C3 ([math]::Abs([double]$serverProgress.shieldDuration - 5) -lt 0.05) `
    "重进护盾时长非 5 秒 $($serverProgress | ConvertTo-Json -Compress)"
  $prof = Read-C3Profiles ""
  Assert-C3Fields $prof.A @{
    balance = 50; ammo = 2; level = 1; skills = "10"; history = 1; pending = "nil"
    lastDeath = $serverProgress.lastDeath; route = "normal"; shieldDuration = [double]$serverProgress.shieldDuration
  } "重进持久化主档"
  Assert-C3 (($prof.A.owned -split ',') -contains "2" -and $prof.A.outgoing -cmatch '/confirmed/') `
    "重进持久档持有列表或结算状态异常 $($prof._raw)"
  $client = Read-C3ClientState
  Assert-C3Fields $client @{
    entry = $serverEntry; voyage = $serverVoyage; hp = 500; death = "nil"; ammo = 2; wallet = 50
    skills = "10"; level = 1; controllable = "true"; hull = "true"; shopBalance = 50; shopAmmo = 2
  } "重进客户端快照与商店视图"
  Save-C3Step "shop_back_checkout" ([ordered]@{
    entry = $serverEntry; voyage = $serverVoyage; revision = [int]$prof.A.revision
    serverBalance = $serverProgress.dbBalance; clientWallet = $client.wallet; ammo = [int]$prof.A.ammo
    history = [int]$prof.A.history; lastDeath = $prof.A.lastDeath; route = $prof.A.route; shieldDuration = [double]$prof.A.shieldDuration
  })
}

function Prepare-C3Mutual([bool]$Leave) {
  Read-DuelProbe client m1_weapon_probe | Out-Null
  Read-DuelProbe client m1_shop_probe | Out-Null
  Read-DuelProbe client m1_contest_probe | Out-Null
  Read-DuelProbe server m1_contest_probe | Out-Null
  Read-DuelProbe server m1_mutual_probe | Out-Null
  $bot = Wait-C3Contest B @{ chosen = "10"; hull = "true"; hp = 500; ammo = 1; wallet = 0; balance = 0 } "乙机器人就绪" 30
  Assert-C3 ($bot.scope -ceq $TestScope) "乙与甲的隔离域不符 $($bot.scope)"
  Wait-C3Contest A @{ chosen = "10"; level = 1; xp = 0; wallet = 0; balance = 0; hp = 500; ammo = 1 } "甲全新 1 级档" | Out-Null

  Start-C3Helm -Bottles '130,80;155,85'
  Collect-C3Bottle A 30 130 80 270
  $aBottle = Wait-C3BottlePickup A 12 100 "甲拾取 100 万贝里漂流瓶"
  Collect-C3Bottle B 30 155 85 270
  $bBottle = Wait-C3BottlePickup B 12 100 "乙拾取 100 万贝里漂流瓶"
  Wait-C3Profiles "bot_contest" @{ balance = 100 } @{ balance = 100 } "双方漂流瓶本金落盘" 20 | Out-Null

  Move-C3Ship A 120 60 90
  Move-C3Ship B 145 60 270
  $aPose = Wait-C3Pose A 120 60 90 "甲 25 米对射位"
  $bPose = Wait-C3Pose B 145 60 270 "乙 25 米对射位"
  $distance = [math]::Sqrt(([double]$bPose.x - [double]$aPose.x) * ([double]$bPose.x - [double]$aPose.x) +
      ([double]$bPose.z - [double]$aPose.z) * ([double]$bPose.z - [double]$aPose.z))
  Assert-C3 ([math]::Abs($distance - 25) -le 0.2) "互杀射位不是 25 米：$distance"
  Invoke-DuelCode client "game:GetService('CameraService').LiveCamera.Yaw = 90 return 'facing'" | Out-Null
  $weapon = Read-ProbeFields (Read-DuelProbe client m1_weapon_probe) "M1_A3"
  Assert-C3 ($weapon.cannon_px -match '^\d+,\d+$' -and $weapon.torpedo_px -match '^\d+,\d+$') `
    "缺少火炮或鱼雷按钮点位 $($weapon.cannon_px) $($weapon.torpedo_px)"

  $preDamageSalvos = @()
  Send-WeaponTouch cannon tap $weapon.cannon_px
  Wait-C3Contest B @{ hp = 380; death = "nil" } "甲霰弹三轮命中乙" 20 | Out-Null
  $preDamageSalvos += Get-C3BotSalvo cannon
  Wait-C3Contest A @{ hp = 380; death = "nil" } "乙霰弹三轮命中甲" 20 | Out-Null
  Send-WeaponTouch torpedo tap $weapon.torpedo_px
  Wait-C3Contest B @{ hp = 280; death = "nil" } "甲首雷命中乙" 20 | Out-Null
  $preDamageSalvos += Get-C3BotSalvo torpedo
  Wait-C3Contest A @{ hp = 280; death = "nil" } "乙首雷命中甲" 20 | Out-Null
  foreach ($round in 2, 3) {
    Wait-C3WeaponReady A torpedo 20 | Out-Null
    Wait-C3WeaponReady B torpedo 20 | Out-Null
    $want = 380 - 100 * $round
    Send-WeaponTouch torpedo tap $weapon.torpedo_px
    $preDamageSalvos += Get-C3BotSalvo torpedo
    Wait-C3Contest B @{ hp = $want; death = "nil" } "甲第 $round 枚鱼雷命中乙" 20 | Out-Null
    Wait-C3Contest A @{ hp = $want; death = "nil" } "乙第 $round 枚鱼雷命中甲" 20 | Out-Null
  }
  Wait-C3Contest A @{ hp = 80; ammo = 1; balance = 100 } "甲合法受损至 80" 15 | Out-Null
  Wait-C3Contest B @{ hp = 80; ammo = 1; balance = 100 } "乙合法受损至 80" 15 | Out-Null
  Wait-C3WeaponReady A cannon 20 | Out-Null
  Wait-C3WeaponReady B cannon 20 | Out-Null

  $shop = Read-C3Shop
  Assert-C3 ($shop.open -eq "false" -and $shop.balance -eq "100") "实战购物前余额或商店状态不符 $($shop | ConvertTo-Json -Compress)"
  Send-WeaponTouch entry tap $shop.entry_px
  $opened = Wait-Duel {
    $s = Read-C3Shop
    if ($s.open -eq "true" -and $s.balance -eq "100" -and $s.pendingBuy -eq "none") { return $s }
  } "甲打开配件商店" 12
  Send-WeaponTouch buy2 tap $opened.buy2_px
  $bought = Wait-Duel {
    $s = Read-C3Shop
    $owned = @($s.owned -split ',')
    if ($s.balance -eq "0" -and $s.pendingBuy -eq "none" -and $s.lastReceipt -like 'purchase_ammo:true:*' -and
        $owned.Count -eq 2 -and $owned -contains "1" -and $owned -contains "2") { return $s }
  } "甲真实点按购买实心弹" 12
  $pcBuyOp = Invoke-DuelCode client "return require('client.main').shopProbe.lastPurchase.operationId"
  Assert-C3 (-not [string]::IsNullOrWhiteSpace($pcBuyOp) -and $bought.confirmed -ceq "2@$pcBuyOp" -and
      $bought.lastIntent -ceq "purchase_ammo:2:$pcBuyOp") "甲购买回执与操作号不一致 $pcBuyOp"
  $profBought = Wait-C3Profiles "bot_contest" @{ balance = 0; ammo = 1 } @{ balance = 100 } "甲购弹主档" 20
  $pcRevision = [int]$profBought.A.revision
  $pcReplay = Invoke-DuelCode client "return require('client.main').contestProbe.replay_purchase()"
  Assert-C3 ($pcReplay -ceq $pcBuyOp) "甲重发购买操作号改变 $pcReplay != $pcBuyOp"
  Wait-C3Mutation A ammo_purchase replay 12 | Out-Null
  Start-Sleep -Milliseconds 200
  $afterPcReplay = Read-C3Shop
  $profAfterPcReplay = Read-C3Profiles "bot_contest"
  Assert-C3 ([double]$afterPcReplay.balance -eq 0 -and [int]$profAfterPcReplay.A.revision -eq $pcRevision) `
    "甲重发购买导致重复扣款或修订号变化 op=$pcReplay rev=$($profAfterPcReplay.A.revision)"
  Send-WeaponTouch switch2 tap $afterPcReplay.switch2_px
  $pcSwitched = Wait-Duel {
    $s = Read-C3Shop
    $c = Read-C3Contest A
    if ($s.ammoId -eq "2" -and $c.ammo -eq "2" -and $s.balance -eq "0") { return $s }
  } "甲正式按钮切换实心弹" 12
  Send-WeaponTouch close tap $pcSwitched.close_px
  Wait-Duel {
    $s = Read-C3Shop
    $c = Read-C3Contest A
    if ($s.open -eq "false" -and $c.ammo -eq "2" -and $c.wallet -eq 0) { return $true }
  } "甲关店后切弹同步" 12 | Out-Null

  $botBuy = Invoke-C3BotAction purchase_ammo
  Wait-C3Contest B @{ ammo = 1; wallet = 0; balance = 0 } "机器人自带接口购弹扣款至 0" 20 | Out-Null
  Wait-C3Mutation B ammo_purchase committed 12 | Out-Null
  $beforeBotReplay = Read-C3Profiles "bot_contest"
  $botReplay = Invoke-C3BotAction purchase_ammo -Replay
  Wait-C3Mutation B ammo_purchase replay 12 | Out-Null
  Start-Sleep -Milliseconds 200
  $afterBotReplay = Read-C3Profiles "bot_contest"
  Assert-C3 ([double]$afterBotReplay.B.balance -eq 0 -and
      [int]$afterBotReplay.B.revision -eq [int]$beforeBotReplay.B.revision) `
    "机器人原号重交购弹导致重复扣款或修订号变化 $($afterBotReplay._raw)"
  $botSelect = Invoke-C3BotAction select_ammo
  Wait-C3Contest B @{ ammo = 2; wallet = 0; balance = 0 } "机器人自带接口切换实心弹" 20 | Out-Null
  Wait-C3Mutation B ammo_equip committed 12 | Out-Null
  $prof = Wait-C3Profiles "bot_contest" @{ balance = 0; ammo = 2 } @{ balance = 0; ammo = 2 } "双方购弹主档" 20
  Assert-C3 (($prof.A.owned -split ',') -contains "2" -and ($prof.B.owned -split ',') -contains "2") "双方持久档未持有实心弹"

  Invoke-DuelCode server "return require('server.main').mutualProbe.arm($($Leave.ToString().ToLower()))" | Out-Null
  $a = Wait-C3Contest A @{ hp = 80; ammo = 2 } "甲正式对射前 80 生命" 15
  $b = Wait-C3Contest B @{ hp = 80; ammo = 2 } "乙正式对射前 80 生命" 15
  $pc = Wait-C3Contest PC @{ hp = 80; ammo = 2 } "客户端同步 80 生命" 15
  return @{
    a = $a; b = $b; pc = $pc; buttons = $weapon; prof = $prof
    bottleRows = @([int]$aBottle.row, [int]$bBottle.row); range = $distance
    preDamageSalvos = $preDamageSalvos; pcBuyOp = $pcBuyOp; botBuyOp = $botBuy.op
    pcReplay = $pcReplay; botReplay = $botReplay.op; botSelect = $botSelect.op
  }
}

function Invoke-C3Mutual {
  $ready = Prepare-C3Mutual $false
  $oldAVoyage = $ready.a.voyage
  $oldBVoyage = $ready.b.voyage
  Invoke-DuelCode client "return require('client.main').contestProbe.remember()" | Out-Null
  Save-C3Step "mutual_ready" ([ordered]@{
    aHp = 80; bHp = 80; ammo = 2; wallet = 0; xp = 0; aVoyage = $oldAVoyage; bVoyage = $oldBVoyage
    range = $ready.range; bottleRows = $ready.bottleRows; preDamageSalvos = $ready.preDamageSalvos
    pcBuyOp = $ready.pcBuyOp; botBuyOp = $ready.botBuyOp; pcReplay = $ready.pcReplay
    botReplay = $ready.botReplay; botSelect = $ready.botSelect
  })

  Invoke-DuelCode server "return require('server.main').contestProbe.interrupt('kill_death_confirm')" | Out-Null
  Send-WeaponTouch cannon tap $ready.buttons.cannon_px
  $sunkA = Wait-C3Contest A @{ hp = 0; hull = "false"; death = [regex]'.+' } "甲被乙在途实心弹击沉" 20
  $sunkB = Wait-C3Contest B @{ hp = 0; hull = "false"; death = [regex]'.+' } "乙先被甲实心弹击沉" 15
  $aDeath = $sunkA.death
  $bDeath = $sunkB.death
  $mut = Wait-Duel {
    $m = Read-ProbeFields (Invoke-DuelCode server "return require('server.main').mutualProbe.read()") "M1_MUTUAL"
    if ($m.ASunkAt -and $m.ASunkAt -ne "nil" -and $m.BSunkAt -and $m.BSunkAt -ne "nil" -and
        $m.ADeath -and $m.BDeath -and $m.BAt -and $m.AAt) { return $m }
  } "互杀探针未记全双方沉没时刻" 15
  Assert-C3 ($mut.AAmmo -ceq "solid" -and $mut.BAmmo -ceq "solid" -and
      $mut.ACount -eq "3" -and $mut.BCount -eq "3" -and
      $mut.ADamage -eq "80" -and $mut.BDamage -eq "80") `
    "互杀弹种或发数异常 $($mut | ConvertTo-Json -Compress)"
  $replyDelay = [double]$mut.BAt - [double]$mut.AAt
  $sunkGap = [double]$mut.ASunkAt - [double]$mut.BSunkAt
  Assert-C3 ($replyDelay -ge 0.15 -and $replyDelay -le 0.8) "乙回击延时不符合约 0.25 秒 $replyDelay"
  Assert-C3 ($sunkGap -gt 0.01 -and $sunkGap -le 3) "未满足乙先沉、在途弹后沉甲 gap=$sunkGap"
  $held = Wait-C3Profiles "bot_contest" @{ balance = 0 } @{ balance = 0 } "阵亡确认断点期间双方余额保持 0" 15
  Save-C3Step "mutual_sunk" ([ordered]@{
    aDeath = $aDeath; bDeath = $bDeath; bSunkAt = [double]$mut.BSunkAt; aSunkAt = [double]$mut.ASunkAt
    sunkGap = $sunkGap; replyDelay = $replyDelay; aCount = 3; bCount = 3
    aDamage = [int]$mut.ADamage; bDamage = [int]$mut.BDamage; aBalance = 0; bBalance = 0
  })

  Invoke-DuelCode server "return require('server.main').contestProbe.interrupt('kill_credit')" | Out-Null
  $interruptedWrites = Wait-Duel {
    $w = Invoke-DuelCode server "return require('server.main').contestProbe.writes()"
    $hit = @($w -split "`r?`n" | Where-Object { $_ -match '^[AB] kill_credit \S+ interrupted ' })
    if ($hit.Count -gt 0) { return ($hit -join "`n") }
  } "kill_credit 断点未拦截到账写入" 20
  $duringCredit = Read-C3Profiles "bot_contest"
  Assert-C3 ([double]$duringCredit.A.balance -eq 0) "kill_credit 拦截期间甲余额已增加 $($duringCredit._raw)"

  Invoke-DuelCode server "return require('server.main').contestProbe.interrupt('kill_credit', true)" | Out-Null
  $lostWrites = Wait-Duel {
    $w = Invoke-DuelCode server "return require('server.main').contestProbe.writes()"
    if ($w -match '(?m)^[AB] kill_credit \S+ reply_lost ') { return $w }
  } "kill_credit 写后丢回包未触发" 25
  Invoke-DuelCode server "return require('server.main').contestProbe.interrupt()" | Out-Null
  $credited = Wait-C3Profiles "bot_contest" @{ balance = 60; incoming = "$bDeath/credited/60/200" } @{ balance = 60; incoming = "$aDeath/credited/60/200" } `
    "双档互杀收益恢复到账" 30
  Save-C3Step "mutual_breakpoints" ([ordered]@{
    creditInterrupted = $true; replyLost = $true; aRevision = [int]$credited.A.revision; bRevision = [int]$credited.B.revision
    aBalance = 60; bBalance = 60
  }) | Out-Null

  $ra = Wait-C3Contest A @{ death = "nil"; hull = "true"; hp = 500; ammo = 2; balance = 60; xp = 0; history = 1; route = "normal"; lastDeath = $aDeath; shieldDuration = 5 } `
    "甲普通复活且经验清零" 40
  $rb = Wait-C3Contest B @{ death = "nil"; hull = "true"; hp = 500; ammo = 2; balance = 60; xp = 50; history = 1; route = "normal"; lastDeath = $bDeath; shieldDuration = 5 } `
    "乙普通复活且惩罚后保留 50 经验" 30
  Assert-C3 ($ra.voyage -cne $oldAVoyage -and $rb.voyage -cne $oldBVoyage) "双方复活后未更换出船编号"
  $profRevived = Wait-C3Profiles "bot_contest" @{
    balance = 60; xp = 0; history = 1; lastDeath = $aDeath; inCount = 1; outCount = 1
  } @{
    balance = 60; xp = 50; history = 1; lastDeath = $bDeath; inCount = 1; outCount = 1
  } "互杀复活后双端持久档核验" 20
  Assert-C3 ($profRevived.A.outgoing -ceq "$aDeath/confirmed/60/200" -and $profRevived.B.outgoing -ceq "$bDeath/confirmed/60/200") `
    "双档阵亡回执未确认 $($profRevived._raw)"
  $pc = Wait-C3Contest PC @{ death = "nil"; hp = 500; ammo = 2; wallet = 60 } "客户端同步互杀复活" 15
  Save-C3Step "mutual_revived" ([ordered]@{
    aXp = [double]$profRevived.A.xp; bXp = [double]$profRevived.B.xp; aBalance = 60; bBalance = 60
    aVoyage = $ra.voyage; bVoyage = $rb.voyage; clientWallet = [double]$pc.wallet; aHistory = 1; bHistory = 1
  })

  $beforeRev = @($profRevived.A.revision, $profRevived.B.revision)
  Invoke-DuelCode server "return require('server.main').mutualProbe.replay_ledger()" | Out-Null
  $replays = Wait-Duel {
    $w = Invoke-DuelCode server "return require('server.main').contestProbe.writes()"
    $found = @($w -split "`r?`n" | Where-Object { $_ -match ' kill_(credit|receipt) \S+ replay ' })
    if ($found.Count -ge 4) { return ($found -join "`n") }
  } "replay_ledger 未产生四笔 replay 写入" 20
  $replayLines = @($replays -split "`r?`n")
  Assert-C3 (($replayLines | Where-Object { $_ -like 'A kill_credit*' }).Count -ge 1 -and
      ($replayLines | Where-Object { $_ -like 'B kill_credit*' }).Count -ge 1 -and
      ($replayLines | Where-Object { $_ -like 'A kill_receipt*' }).Count -ge 1 -and
      ($replayLines | Where-Object { $_ -like 'B kill_receipt*' }).Count -ge 1) "四笔重放类型不全 $replays"
  $afterReplay = Read-C3Profiles "bot_contest"
  Assert-C3 ([int]$afterReplay.A.revision -eq [int]$beforeRev[0] -and [int]$afterReplay.B.revision -eq [int]$beforeRev[1] -and
      [double]$afterReplay.A.xp -eq 0 -and [double]$afterReplay.B.xp -eq 50 -and
      [double]$afterReplay.A.balance -eq 60 -and [double]$afterReplay.B.balance -eq 60) `
    "重放四笔旧账后修订号或数值变化 $($afterReplay._raw)"
  Save-C3Step "mutual_replay" ([ordered]@{
    aRevisionBefore = [int]$beforeRev[0]; aRevisionAfter = [int]$afterReplay.A.revision
    bRevisionBefore = [int]$beforeRev[1]; bRevisionAfter = [int]$afterReplay.B.revision
    replayCount = $replayLines.Count; replayLines = $replayLines
  }) | Out-Null
}

function Invoke-C3Leave {
  $ready = Prepare-C3Mutual $true
  Save-C3Step "leave_ready" ([ordered]@{
    aHp = 80; bHp = 80; ammo = 2; bVoyage = $ready.b.voyage; range = $ready.range
    bottleRows = $ready.bottleRows; preDamageSalvos = $ready.preDamageSalvos
    pcBuyOp = $ready.pcBuyOp; botBuyOp = $ready.botBuyOp; botReplay = $ready.botReplay; botSelect = $ready.botSelect
  })
  Send-WeaponTouch cannon tap $ready.buttons.cannon_px
  $mut = Wait-Duel {
    $m = Read-ProbeFields (Invoke-DuelCode server "return require('server.main').mutualProbe.read()") "M1_MUTUAL"
    if ($m.beforeLeave -and $m.cleared -and $m.BDeath) { return $m }
  } "乙沉船后下一物理步未完成离场清理" 20
  Assert-C3 ($mut.beforeLeave -ceq "true" -and $mut.cleared -ceq "true") "乙离场前余弹不存在或离场后未清空 $($mut | ConvertTo-Json -Compress)"
  Assert-C3 ($mut.AAmmo -ceq "solid" -and $mut.BAmmo -ceq "solid" -and
      $mut.ACount -eq "3" -and $mut.BCount -eq "3" -and
      $mut.ADamage -eq "80" -and $mut.BDamage -eq "80") "离场场景原生实心弹齐射异常 $($mut | ConvertTo-Json -Compress)"
  $bDeathId = $mut.BDeath
  $leaveGap = [double]$mut.leaveAt - [double]$mut.BSunkAt
  Assert-C3 ($leaveGap -ge 0 -and $leaveGap -lt 1) "乙未在沉船后紧接着离场 leaveGap=$leaveGap"

  $cleanField = Wait-Duel {
    $line = Invoke-DuelCode server @'
local m = require("server.main")
local r = m.runtime
local salvos, ships = 0, 0
for _, v in pairs(r.areaState.objects) do
  if v.kind == "salvo" then salvos = salvos + 1 elseif v.kind == "ship" then ships = ships + 1 end
end
return table.concat({ "M1_LEAVE_FIELD", "salvos=" .. salvos, "ships=" .. ships,
  "privateEmpty=" .. tostring(next(r.areaState.shotsBySalvo) == nil),
  "bodies=" .. #m.shipBody:list_ship_poses(), "occupied=" .. r.registry.occupiedCapacity,
  "bPresent=" .. tostring(r.registry.sessionsByAccount.bot_contest ~= nil) }, " ")
'@
    $f = Read-ProbeFields $line "M1_LEAVE_FIELD"
    if ($f.salvos -eq "0" -and $f.ships -eq "1" -and $f.privateEmpty -eq "true" -and $f.bodies -eq "1" -and
        $f.occupied -eq "1" -and $f.bPresent -eq "false") { return $f }
  } "乙离场后余弹、私有发射记录、船体或泊位未清空" 15
  $survived = Wait-C3Contest A @{ hp = 80; death = "nil"; streak = 1 } "甲未被乙余弹命中" 15
  $profA = Wait-C3Profiles "bot_contest" @{ balance = 60; xp = 50; inCount = 1 } $null "甲离场收益持久档到账" 20
  Assert-C3 ($profA.A.incoming -ceq "$bDeathId/credited/60/200") "甲持久档入账来源不是本次乙阵亡 $($profA._raw)"
  $pc = Wait-C3Contest PC @{ hp = 80; wallet = 60; death = "nil" } "客户端同步甲存活与到账" 15
  $departed = Wait-Duel {
    $p = Read-C3Profiles "bot_contest"
    if ($p.B.pending -ceq $bDeathId -and $p.B.offline -ceq "true") { return $p }
  } "乙离场持久档未记录离线暂停" 20
  Assert-C3 ([int]$departed.B.outCount -eq 1 -and $departed.B.outgoing.StartsWith("$bDeathId/")) `
    "乙离场时产生了无关阵亡记录 $($departed._raw)"
  Save-C3Step "leave_cleanup" ([ordered]@{
    deathId = $bDeathId; beforeLeave = $true; cleared = $true; leaveGapSeconds = $leaveGap
    salvos = 0; bodies = 1; aHp = 80; clientHp = [double]$pc.hp; aBalance = 60; aXp = 50; bOffline = $true
  })

  Wait-Duel {
    $v = Invoke-DuelCode server "local p=require('server.main').contestProbe return p and p.stop() or 'cleaned'"
    if ($v -eq "cleaned" -or $v -match '(?:^|\s)clean=true(?:\s|$)') { return $true }
  } "旧争夺探针未完全退出" 15 | Out-Null
  Invoke-DuelCode server "if require('server.main').mutualProbe then require('server.main').mutualProbe.stop() end return 'stopped'" | Out-Null
  Read-DuelProbe server m1_contest_probe | Out-Null
  $rb = Wait-C3Contest B @{ death = "nil"; hull = "true"; hp = 500; history = 1; route = "normal"; lastDeath = $bDeathId; shieldDuration = 5 } `
    "乙重入后普通复活" 50
  $final = Wait-C3Profiles "bot_contest" @{
    balance = 60; xp = 50; inCount = 1; history = 0
  } @{
    outgoing = "$bDeathId/confirmed/60/200"; outCount = 1; history = 1; lastDeath = $bDeathId; route = "normal"; pending = "nil"
  } "乙重入复活后甲到账与乙回执双档核验" 30
  Assert-C3 ($final.A.incoming -ceq "$bDeathId/credited/60/200") "乙重入后甲到账记录不符 $($final._raw)"
  $pcEnd = Read-C3Contest PC
  Assert-C3 ([double]$pcEnd.hp -eq 80 -and $pcEnd.death -eq "nil" -and $pcEnd.ownVisual -eq "true") "客户端甲船状态异常 $($pcEnd._line)"
  Save-C3Step "leave_settled" ([ordered]@{
    deathId = $bDeathId; aRevision = [int]$final.A.revision; bRevision = [int]$final.B.revision
    aBalance = [double]$final.A.balance; aXp = [double]$final.A.xp; bOutgoing = $final.B.outgoing
    bHistory = [int]$final.B.history; bRoute = $final.B.route; bVoyage = $rb.voyage; clientHp = [double]$pcEnd.hp
  })
}

function Invoke-C3Join {
  $gate = Wait-Duel {
    $line = Invoke-DuelCode server @'
local m = require("server.main")
local r = m.runtime
local a = r.beforeJoin
local bot = r.registry.sessionsByAccount.bot_auto_1
local pickup = bot and bot.combat and bot.combat.pickup
local s = r.pickups.sites[1]
local player
for _, p in pairs(r.registry.sessionsByAccount) do if p.actorKind == "player" then player = p end end
return table.concat({
  "M1_C3_GATE", "before=" .. tostring(a and a.occupied), "id=" .. tostring(a and a.id),
  "at=" .. tostring(a and a.at), "batch=" .. tostring(a and a.batch), "siteBatch=" .. tostring(s.batch),
  "active=" .. tostring(s.active), "next=" .. tostring(s.respawnAt), "occupied=" .. r.registry.occupiedCapacity,
  "bot=" .. tostring(bot and bot.voyageId), "paid=" .. tostring(pickup and pickup.status),
  "playerEntry=" .. tostring(player and player.entryId), "serverTime=" .. game:GetService("World"):GetServerTime(),
}, " ")
'@
    $f = Read-ProbeFields $line "M1_C3_GATE"
    if ($f.before -eq "1" -and $f.paid -ceq "confirmed" -and $f.playerEntry -ne "nil") { return $f }
  } "等待机器人开箱到账后 PC 首次入场" 90
  Assert-C3 ($gate.before -ceq "1" -and $gate.siteBatch -ceq $gate.batch -and $gate.active -ceq "false" -and $gate.id -cmatch ':chest:1:') `
    "首次入场前宝箱批次或占用不符 $gate"
  $nextExpected = [double]$gate.at + 180
  Assert-C3 ([math]::Abs([double]$gate.next - $nextExpected) -lt 0.01) "宝箱下次刷新不是领取后 180 秒 next=$($gate.next) 预期 $nextExpected"

  Read-DuelProbe client m1_contest_probe | Out-Null
  Start-C3Helm
  Read-DuelProbe server m1_join_probe | Out-Null
  Read-DuelProbe client m1_join_probe | Out-Null
  Invoke-DuelCode client "game:GetService('CameraService').LiveCamera.Yaw = 0 return 'north'" | Out-Null
  Move-C3Ship A 150 124 0
  $island = Read-ProbeFields (Invoke-DuelCode server "return require('server.main').joinProbe.island()") "M1_ISLAND"
  Assert-C3 ($island.entry -ceq $gate.playerEntry -and $island.before -eq "1" -and $island.batch -ceq $gate.batch -and $island.active -eq "false") `
    "岛前批次回执异常 $($island | ConvertTo-Json -Compress)"
  Assert-C3 ($island.claimed -ceq $gate.id) "岛前已领取宝箱 ID 与 gate 不一致 $($island.claimed) != $($gate.id)"
  Start-Sleep -Milliseconds 600
  $pcInit = Read-C3Contest PC
  $areaInit = Read-ProbeFields (Invoke-DuelCode client @'
local m = require("client.main")
local area = m.runtime.syncState.area
local chests = 0
for _, v in pairs(area.objects) do if v.item == "chest" then chests = chests + 1 end end
return "M1_C3_AREA chests=" .. chests .. " version=" .. area.version
'@) "M1_C3_AREA"
  Assert-C3 ([int]$areaInit.chests -eq 0 -and $pcInit.claim -eq "nil" -and -not $pcInit.chest) `
    "中途入场错误收到已领取宝箱或补发归属 area=$($areaInit | ConvertTo-Json -Compress) pc=$($pcInit._line)"
  Save-C3Step "join_first_area" ([ordered]@{
    entry = $gate.playerEntry; claimedId = $gate.id; claimedAt = [double]$gate.at; batch = [int]$gate.batch
    areaChests = 0; claim = $null; respawnAt = [double]$gate.next
  })

  $mark = Read-ProbeFields (Invoke-DuelCode server "return require('server.main').joinProbe.approach_point()") M1_APPROACH
  $outside = if ([double]$mark.botX -lt 150) { 120 } else { 180 }
  Move-C3Ship B $outside 88
  Move-C3Ship B 10 60 90
  Move-C3Ship A $mark.x $mark.z 270
  Invoke-DuelCode server "return require('server.main').joinProbe.arm()" | Out-Null
  $approach = Read-ProbeFields (Invoke-DuelCode client "return require('client.main').joinProbe.approach()") "M1_JOIN"
  Assert-C3 ([int]$approach.initial -gt 0) "客户端入视观察未启动 initial=$($approach.initial)"
  $clientSalvo = Wait-Duel {
    $c = Read-ProbeFields (Invoke-DuelCode client "return require('client.main').joinProbe.read()") "M1_JOIN"
    if ($c.fraction -and $c.visual -and $c.salvo) { return $c }
  } "客户端未捕获齐射入视首帧" 20
  $serverSalvo = Wait-Duel {
    $s = Read-ProbeFields (Invoke-DuelCode server "return require('server.main').joinProbe.read()") "M1_JOIN"
    if ($s.fraction -and $s.salvo -and $s.accepted -eq "true") { return $s }
  } "服务端未捕获齐射入视" 15
  Assert-C3 (-not [string]::IsNullOrWhiteSpace($clientSalvo.salvo) -and $clientSalvo.salvo -ceq $serverSalvo.salvo) `
    "双端观测的齐射号不一致 client=$($clientSalvo.salvo) server=$($serverSalvo.salvo)"
  $sFrac = [double]$serverSalvo.fraction
  $cFrac = [double]$clientSalvo.fraction
  $visual = [double]$clientSalvo.visual
  Assert-C3 ($sFrac -ge 0.25 -and $sFrac -le 0.6 -and $cFrac -ge 0.25 -and $cFrac -le 0.6) `
    "入视进度不在约 40% 区间 server=$sFrac client=$cFrac"
  Assert-C3 ([math]::Abs($sFrac - $visual) -le 0.12 -and [int]$clientSalvo.flight -eq 3 -and [int]$clientSalvo.spawned -eq 3 -and [int]$clientSalvo.flashes -eq 0) `
    "首帧弹体位次或炮口闪光重放异常 client=$($clientSalvo | ConvertTo-Json -Compress)"
  Save-C3Step "join_salvo_entry" ([ordered]@{
    salvo = $clientSalvo.salvo; serverFraction = $sFrac; clientFraction = $cFrac; visualFraction = $visual
    flight = [int]$clientSalvo.flight; spawned = [int]$clientSalvo.spawned; flashes = 0
  })

  Start-Sleep -Milliseconds 1500
  foreach ($round in 1, 2) {
    Invoke-DuelCode client @'
local m = require("client.main")
local r = m.runtime
local result = require("client.rules.sync_client").request_area(r.syncState, r.elapsedSeconds)
r:send_message(assert(result.message))
return "sent"
'@ | Out-Null
    Wait-Duel {
      $line = Invoke-DuelCode client @'
local m = require("client.main")
local area = m.runtime.syncState.area
local stats = m.combatHud.vfx.stats
local left = 0
for _ in pairs(m.combatHud.vfx.projectiles) do left = left + 1 end
return table.concat({ "M1_C3_PULL", "pending=" .. tostring(area.pending ~= nil), "spawned=" .. stats.spawnedProjectiles,
  "splashes=" .. stats.waterSplashes, "flashes=" .. stats.muzzleFlashes, "left=" .. left }, " ")
'@
      $f = Read-ProbeFields $line "M1_C3_PULL"
      if ($f.pending -eq "false" -and [int]$f.splashes -ge 3) { return $f }
    } "第 $round 次落水重拉未结算完或 pending 未清空" 20 | Out-Null
    if ($round -eq 1) {
      Move-C3Ship A 150 124 0
      Invoke-DuelCode server "return require('server.main').joinProbe.island()" | Out-Null
      Start-Sleep -Milliseconds 500
    }
  }
  $pullEnd = Read-ProbeFields (Invoke-DuelCode client @'
local m = require("client.main")
local stats = m.combatHud.vfx.stats
local left = 0
for _ in pairs(m.combatHud.vfx.projectiles) do left = left + 1 end
return table.concat({ "M1_C3_PULL", "spawned=" .. stats.spawnedProjectiles, "splashes=" .. stats.waterSplashes,
  "flashes=" .. stats.muzzleFlashes, "left=" .. left }, " ")
'@) "M1_C3_PULL"
  Assert-C3 ([int]$pullEnd.spawned -eq 3 -and [int]$pullEnd.splashes -eq 3 -and [int]$pullEnd.flashes -eq 0 -and [int]$pullEnd.left -eq 0) `
    "两次区域重拉后重放了弹道、闪光或残留弹体 $($pullEnd | ConvertTo-Json -Compress)"
  $clientStopped = Invoke-DuelCode client "return require('client.main').joinProbe.stop()"
  Assert-C3 ($clientStopped -match '(?:^|\s)hits=3(?:\s|$)' -and $clientStopped -match '(?:^|\s)remaining=false(?:\s|$)') `
    "客户端弹体命中或回收统计异常 $clientStopped"
  Invoke-DuelCode server "if require('server.main').joinProbe then require('server.main').joinProbe.stop() end return 'ok'" | Out-Null
  Invoke-DuelCode client "game:GetService('CameraService').LiveCamera.Yaw = 0 return 'north'" | Out-Null

  $waitBatchSec = [int][math]::Ceiling($nextExpected - [double]$gate.serverTime + 30)
  if ($waitBatchSec -lt 30) { $waitBatchSec = 30 }
  $batchTwo = Wait-Duel {
    $p = Read-C3Contest PC
    if ($p.chest -and $p.chest.EndsWith(":chest:1:2") -and $p.chestModel -ceq $p.chest) { return $p }
    if ($nextExpected - [double]$p.time -gt 5) { Start-Sleep -Seconds 4 }
  } "180 秒后客户端未出现第 2 批宝箱对象（预算 $waitBatchSec 秒）" $waitBatchSec
  Start-Sleep -Milliseconds 400
  $siteTwo = Invoke-DuelCode server @'
local m = require("server.main")
local s = m.runtime.pickups.sites[1]
local bot = m.runtime.registry.sessionsByAccount.bot_auto_1
return table.concat({ "M1_C3_SITE", "batch=" .. s.batch, "active=" .. tostring(s.active),
  "id=" .. tostring(s.object.id), "activeFrom=" .. tostring(s.activeFrom), "botVoyage=" .. tostring(bot and bot.voyageId) }, " ")
'@
  $siteF = Read-ProbeFields $siteTwo "M1_C3_SITE"
  Assert-C3 ($siteF.batch -eq "2" -and $siteF.active -eq "true" -and $siteF.id -ceq $batchTwo.chest -and
      [math]::Abs([double]$siteF.activeFrom - $nextExpected) -lt 0.01) "服务端第 2 批宝箱或刷新时间不符 $siteTwo"

  $profJoin = Read-C3Profiles ""
  Assert-C3Fields $profJoin.A @{ skills = "10"; history = 0; pending = "nil"; inCount = 0 } "中途加入 PC 持久化主档"
  $pcNow = Read-C3Contest PC
  $clientNow = Read-C3ClientState
  Assert-C3 ([double]$pcNow.wallet -eq [double]$clientNow.wallet -and [double]$pcNow.wallet -eq [double]$profJoin.A.balance -and
      [double]$pcNow.hp -eq [double]$clientNow.hp -and $pcNow.voyage -ceq $clientNow.voyage -and
      $pcNow.claim -eq "nil") "中途加入双端快照或主档余额不一致 pc=$($pcNow._line) client=$($clientNow | ConvertTo-Json -Compress)"
  Save-C3Step "join_batch_two" ([ordered]@{
    firstId = $gate.id; secondId = $batchTwo.chest; model = $batchTwo.chestModel; batch = [int]$siteF.batch
    activeFrom = [double]$siteF.activeFrom; elapsed = [double]$siteF.activeFrom - [double]$gate.at; claim = $pcNow.claim
    spawned = [int]$pullEnd.spawned; splashes = [int]$pullEnd.splashes; aBalance = [double]$profJoin.A.balance; botVoyage = $siteF.botVoyage
  })
}

function Invoke-C3Special {
  param([AllowEmptyString()][string]$ScenarioName = "")
  if ([string]::IsNullOrWhiteSpace($ScenarioName)) { $ScenarioName = $Scenario }
  $valid = @("Shop", "ShopBack", "Mutual", "Leave", "Join")
  if ($ScenarioName -notin $valid) { throw "未知 C3 专项 Scenario=$ScenarioName，支持 $($valid -join ',')" }

  $script:C3PlaySession = $report.play_session
  $report.c3.scenario = $ScenarioName
  $report.c3.passed = $false
  $report.phase = "c3_$ScenarioName"
  Save-Report

  $serverContest = $ScenarioName -in @("Shop", "Mutual", "Leave")
  try {
    $pre = Read-C3Preflight
    if ($pre.scope -cne $TestScope -or $pre.entry -cne $serverEntry -or $pre.voyage -cne $serverVoyage) {
      throw "首船或隔离域不匹配 $($pre | ConvertTo-Json -Compress)"
    }
    $script:C3Entry = $pre.entry
    $script:C3Voyage = $pre.voyage
    switch ($ScenarioName) {
      "Shop" { Invoke-C3Shop }
      "ShopBack" { Invoke-C3ShopBack }
      "Mutual" { Invoke-C3Mutual }
      "Leave" { Invoke-C3Leave }
      "Join" { Invoke-C3Join }
    }
    $report.c3.passed = $true
    Save-Report
  } finally {
    Stop-C3ContestProbes $serverContest
    Save-Report
  }
  if ($report.c3.cleanupError) { throw $report.c3.cleanupError }
}
