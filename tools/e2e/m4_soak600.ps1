# M4-C1 100 名本地机器人 600 秒（60×10s）持续交火实机编排（issue #86）。
# 缺省只打印计划；-Apply 必须显式配 -TestGate，只在临时 stage 副本切换测试门禁。
# 用法（仓库根）：
#   pwsh -NoProfile -File tools/e2e/m4_soak600.ps1
#   pwsh -NoProfile -File tools/e2e/m4_soak600.ps1 -Apply -TestGate [-EditorInstance 19857] [-OutDir tmp/m4-soak600-xxx]
# 独立实测副场（同一候选单独开场，不混入主场样本）：
#   复用 M3 机位采集 32/100 formed/volley/impact/midFight 截图与帧耗：
#   pwsh -NoProfile -Command "& tools/e2e/m2_pressure.ps1 -EditorInstance 19857 -Size 32,100 -OutDir tmp/m3-86-screenshots -Apply"
#   M3 同刻齐射/持续混战独立指标（不自动截图；不得用分散首轮冒充齐射）：
#   pwsh -NoProfile -Command "& tools/e2e/m3_load.ps1 -Size 32,100 -Scenario volley -EditorInstance 19857 -OutDir tmp/m3-86-volley -Apply"
#   pwsh -NoProfile -Command "& tools/e2e/m3_load.ps1 -Size 32,100 -Scenario autoaim -EditorInstance 19857 -OutDir tmp/m3-86-midfight -Apply"
param(
  [string]$EditorInstance = "19857",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor/cli/editor-cli.exe"),
  [string]$OutDir = "",
  [switch]$Persistent,
  [switch]$KeepPlaying,
  [switch]$TestGate,
  [switch]$SelfTest,
  [switch]$TargetedSupplement,
  [switch]$Apply
)

$script:M4ViewRequiredFields = @(
  "duration_s", "sample_count", "avg_fps", "low1_fps", "max_frame_ms", "over_50ms_count",
  "render_samples", "render_fps_avg", "render_fps_min", "lua_kib", "lua_start_kib"
)
$script:M4SegmentRequiredFields = @(
  "chestContest", "treeBlocks", "gateBlocks",
  "reviveAccepted", "reviveRespawned", "reviveRedeparted",
  "godlikeGateIn", "godlikeGateOut", "godlikeCenter"
)

function ConvertTo-M4Number {
  param($Value)
  if ($null -eq $Value -or "$Value" -eq "" -or "$Value" -eq "none") { return $null }
  if ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) { return [double]$Value }
  try {
    return [double]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture)
  } catch { return $null }
}

function ConvertTo-M4Literal([double]$Value) {
  return [string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0:G17}", $Value)
}

function ConvertTo-M4Integer {
  param($Value)
  $number = ConvertTo-M4Number $Value
  if ($null -eq $number) { return $null }
  return [long][math]::Truncate($number)
}

function Get-M4MetricValue {
  param($Object, [string]$Name)
  if ($null -eq $Object) { return $null }
  if ($Object -is [System.Collections.IDictionary]) {
    if ($Object.Contains($Name)) { return $Object[$Name] }
    return $null
  }
  $property = $Object.PSObject.Properties[$Name]
  if ($property) { return $property.Value }
  return $null
}

function Test-M4FiniteNumber {
  param($Value, [double]$Minimum = 0, [switch]$Positive)
  $number = ConvertTo-M4Number $Value
  if ($null -eq $number -or [double]::IsNaN($number) -or [double]::IsInfinity($number)) { return $false }
  if ($Positive) { return $number -gt $Minimum }
  return $number -ge $Minimum
}

function Test-M4MetricNumber {
  param($Object, [string]$Name, [double]$Minimum = 0, [switch]$Positive)
  $value = Get-M4MetricValue $Object $Name
  if ($null -eq $value -or "$value" -eq "none" -or "$value" -eq "") { return $false }
  return (Test-M4FiniteNumber $value $Minimum -Positive:$Positive)
}

function ConvertTo-M4CameraReply {
  param([string]$Line, [ValidateSet("set", "check", "restore")][string]$ExpectedAction = "set")
  $fields = @{}
  if ($Line -and $Line.Trim() -match '^M4_CAM\s+(.+)$') {
    foreach ($token in ($Matches[1] -split '\s+')) {
      if ($token -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $fields[$Matches[1]] = $Matches[2] }
    }
  }
  $ok = $false
  $reason = "invalid_reply"
  if ($fields.Count -gt 0) {
    $action = [string]$fields.action
    if ($action -ne $ExpectedAction) { $reason = "action_mismatch" }
    elseif ($fields.ok -ne "1") { $reason = if ($fields.reason) { [string]$fields.reason } else { "not_ok" } }
    elseif ($ExpectedAction -eq "restore") {
      if ($fields.saved -eq "0") { $ok = $true; $reason = "none" }
      elseif ($fields.saved -ne "1") { $reason = "saved_missing" }
      elseif ($fields.mode_ok -eq "1" -and $fields.tracking_ok -eq "1") {
        $extrasOk = $true
        foreach ($key in @("camera_type_ok", "user_rotate_ok", "cframe_ok", "cframe_required")) {
          if (-not $fields.ContainsKey($key)) { $extrasOk = $false }
        }
        if ($extrasOk) {
          foreach ($key in @("camera_type_ok", "user_rotate_ok")) {
            if ($fields[$key] -ne "1") { $extrasOk = $false }
          }
          if ($fields.cframe_required -notin @("0", "1")) { $extrasOk = $false }
          if ($extrasOk -and $fields.cframe_required -eq "1") {
            if ($fields.cframe_ok -ne "1") { $extrasOk = $false }
            if (-not $fields.ContainsKey("cframe_pos_err") -or -not $fields.ContainsKey("cframe_look_dot")) {
              $extrasOk = $false
            } else {
              if (-not (Test-M4FiniteNumber $fields.cframe_pos_err 0) -or
                  (ConvertTo-M4Number $fields.cframe_pos_err) -gt 0.05) { $extrasOk = $false }
              if (-not (Test-M4FiniteNumber $fields.cframe_look_dot 0) -or
                  (ConvertTo-M4Number $fields.cframe_look_dot) -lt 0.999) { $extrasOk = $false }
            }
          }
        }
        if ($extrasOk) { $ok = $true; $reason = "none" } else { $reason = "restore_mismatch" }
      } else { $reason = "restore_mismatch" }
    } else {
      if ($fields.mode_ok -ne "1") { $reason = "mode_not_fixed" }
      elseif ($fields.tracking_none -ne "1") { $reason = "tracking_not_cleared" }
      elseif (-not $fields.ContainsKey("camera_type_ok") -or $fields.camera_type_ok -ne "1") { $reason = "camera_type_not_fixed" }
      elseif (-not $fields.ContainsKey("user_rotate_ok") -or $fields.user_rotate_ok -ne "1") { $reason = "user_rotate_not_disabled" }
      elseif (-not (Test-M4FiniteNumber $fields.pos_err 0)) { $reason = "position_missing" }
      elseif (-not (Test-M4FiniteNumber $fields.look_dot 0)) { $reason = "look_missing" }
      elseif ((ConvertTo-M4Number $fields.pos_err) -gt 0.05) { $reason = "position_mismatch" }
      elseif ((ConvertTo-M4Number $fields.look_dot) -lt 0.999) { $reason = "look_mismatch" }
      else { $ok = $true; $reason = "none" }
    }
  }
  return [ordered]@{
    ok = $ok; action = "$($fields.action)"; reason = $reason; fields = $fields; line = $Line
  }
}

function ConvertTo-M4ViewMetrics {
  param([string]$Line)
  if (-not $Line -or $Line.Trim() -notmatch '^M4_VIEW\s+(.+)$') { return $null }
  $fields = @{}
  foreach ($token in ($Matches[1] -split '\s+')) {
    if ($token -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $fields[$Matches[1]] = $Matches[2] }
  }
  if (-not $fields.ContainsKey("run")) { return $null }
  $missing = @($script:M4ViewRequiredFields | Where-Object {
    -not $fields.ContainsKey($_) -or [string]$fields[$_] -eq "none" -or [string]$fields[$_] -eq ""
  })
  return [ordered]@{
    run = [string]$fields.run
    label = [string]$fields.label
    clock = [string]$fields.clock
    duration_s = (ConvertTo-M4Number $fields.duration_s)
    sample_count = (ConvertTo-M4Integer $fields.sample_count)
    avg_fps = (ConvertTo-M4Number $fields.avg_fps)
    low1_fps = (ConvertTo-M4Number $fields.low1_fps)
    max_frame_ms = (ConvertTo-M4Number $fields.max_frame_ms)
    over_50ms_count = (ConvertTo-M4Integer $fields.over_50ms_count)
    render_samples = (ConvertTo-M4Integer $fields.render_samples)
    render_fps_avg = (ConvertTo-M4Number $fields.render_fps_avg)
    render_fps_min = (ConvertTo-M4Number $fields.render_fps_min)
    lua_kib = (ConvertTo-M4Number $fields.lua_kib)
    lua_start_kib = (ConvertTo-M4Number $fields.lua_start_kib)
    missing_fields = @($missing)
  }
}

function Update-M4StageMainText {
  param([string]$Text, [switch]$TestGate)
  if (-not $TestGate) {
    return [ordered]@{ applied = $false; mode = "production"; text = $Text; reason = "switch_off" }
  }
  $anchor = 'local TEST_GATE_MODE = runtime.DEFAULT_TEST_GATE_MODE'
  $count = ([regex]::Matches($Text, [regex]::Escape($anchor))).Count
  if ($count -ne 1) { throw "隔离 stage main 测试门禁锚点数量异常：$count" }
  return [ordered]@{
    applied = $true; mode = "test"; reason = "isolated_stage_switch"
    text = $Text.Replace($anchor, 'local TEST_GATE_MODE = "test"')
  }
}

function Get-M4ShotPlan {
  param($Anchors)
  $gx = ConvertTo-M4Number (Get-M4MetricValue $Anchors "gateX")
  $gz = ConvertTo-M4Number (Get-M4MetricValue $Anchors "gateZ")
  $cx = ConvertTo-M4Number (Get-M4MetricValue $Anchors "chestX")
  $cz = ConvertTo-M4Number (Get-M4MetricValue $Anchors "chestZ")
  if ($null -eq $gx) { $gx = 0 }
  if ($null -eq $gz) { $gz = 0 }
  if ($null -eq $cx) { $cx = 0 }
  if ($null -eq $cz) { $cz = 0 }
  return @(
    [ordered]@{ key = "p1_far"; at = 12; name = "01-phase1-far"; category = "远景全海域"; coords = @(0, 150, 320, 0, 0, 58) },
    [ordered]@{ key = "p1_gate"; at = 55; name = "02-phase1-gate"; category = "港门拦截"; coords = @(($gx + 26), 22, ($gz + 26), $gx, 0, $gz) },
    [ordered]@{ key = "p2_melee"; at = 150; name = "03-phase2-melee"; category = "中岛混战复杂皮肤同屏"; coords = @(0, 24, 112, 0, 0, 68) },
    [ordered]@{ key = "p2_tree"; at = 210; name = "04-phase2-tree"; category = "树干遮挡/岛屿近景"; coords = @(($cx + 18), 12, ($cz + 18), $cx, 0, $cz) },
    [ordered]@{ key = "p3_auto"; at = 335; name = "05-phase3-auto-repair-ignite"; category = "港外自瞄损管点燃"; coords = @(-56, 20, 100, 0, 0, 68) },
    [ordered]@{ key = "p4_revive"; at = 505; name = "06-phase4-staggered-revive"; category = "错开阵亡采购复活"; coords = @(56, 26, 110, 0, 0, 68) },
    [ordered]@{ key = "final_near"; at = 588; name = "07-final-near"; category = "近景复查"; coords = @(10, 12, 92, 0, 0, 66) }
  )
}

function Get-M4TargetedShotPlan {
  return @(
    [ordered]@{ key = "t_soften_far"; at = 2; name = "T01-soften-far"; category = "定向十杀海域远景"; coords = @(238, 88, 190, 205, 0, 72); stage = "soften"; minElapsed = 1 },
    [ordered]@{ key = "t_soften_near"; at = 7; name = "T02-soften-near"; category = "定向十杀近景对峙"; coords = @(233, 26, 130, 209, 0, 76); stage = "soften"; minElapsed = 5 },
    [ordered]@{ key = "t_kills_near"; at = 0; name = "T03-kills-near"; category = "定向连杀近景"; coords = @(226, 25, 27, 225, 0, 71); stage = "kills"; minElapsed = 0 },
    [ordered]@{ key = "t_gate_in"; at = 0; name = "T04-godlike-gate-in"; category = "十杀船过门入港"; coords = @(153, 18, 43, 175, 0, 12); stage = "gateIn"; minElapsed = 0 },
    [ordered]@{ key = "t_harbor_center"; at = 0; name = "T05-godlike-harbor-center"; category = "十杀船进入港心"; coords = @(222, 25, 28, 187.5, 0, 0); stage = "center"; minElapsed = 0 },
    [ordered]@{ key = "t_gate_out"; at = 0; name = "T06-godlike-gate-out"; category = "十杀船过门出港"; coords = @(148, 18, 45, 164, 0, 24); stage = "gateOut"; minElapsed = 0 },
    [ordered]@{ key = "t_done_far"; at = 0; name = "T07-godlike-done-sea"; category = "十杀完成海域复查"; coords = @(232, 92, 142, 158, 0, 22); stage = "done"; minElapsed = 0 }
  )
}

function Test-M4AnchorFields {
  param($Anchors)
  if ($null -eq $Anchors) { return $false }
  foreach ($key in @("gateX", "gateZ", "chestX", "chestZ", "seaY")) {
    $value = [string](Get-M4MetricValue $Anchors $key)
    if ($value -notmatch '^-?[0-9]+(\.[0-9]+)?$') { return $false }
  }
  foreach ($key in @("gateOk", "chestOk", "seaOk")) {
    if ([string](Get-M4MetricValue $Anchors $key) -ne "1") { return $false }
  }
  return $true
}

function Get-M4ShotGaps {
  param($Shots, $ExpectedShots)
  $gaps = @()
  $byKey = @{}
  foreach ($shot in @($Shots)) {
    if ($null -eq $shot) { continue }
    $key = [string](Get-M4MetricValue $shot "key")
    if (-not $key) { $key = [string](Get-M4MetricValue $shot "name") }
    if (-not $key) { continue }
    if ($byKey.ContainsKey($key)) { $gaps += "截图重复 $key" }
    else { $byKey[$key] = $shot }
  }
  foreach ($expected in @($ExpectedShots)) {
    $key = [string]$expected.key
    $name = [string]$expected.name
    if (-not $byKey.ContainsKey($key)) { $gaps += "缺少截图 $name($key)"; continue }
    $shot = $byKey[$key]
    $valid = Get-M4MetricValue $shot "valid"
    $reasonCode = [string](Get-M4MetricValue $shot "reason_code")
    if ($valid -ne $true -or $reasonCode -ne "FRAME_VALID") {
      $gaps += "截图帧无效 $name：$reasonCode"
    }
    $hash = [string](Get-M4MetricValue $shot "sha256")
    if ($hash -notmatch '^[0-9A-Fa-f]{64}$') { $gaps += "截图缺 SHA-256 $name" }
    if ((Get-M4MetricValue $shot "camera_ok") -ne $true) { $gaps += "相机证据无效 $name" }
    $setReply = ConvertTo-M4CameraReply ([string](Get-M4MetricValue $shot "camera")) "set"
    if (-not $setReply.ok) { $gaps += "相机设置回读失败 $name：$($setReply.reason)" }
    $checkReply = ConvertTo-M4CameraReply ([string](Get-M4MetricValue $shot "camera_check")) "check"
    if (-not $checkReply.ok) { $gaps += "截图前相机回读失败 $name：$($checkReply.reason)" }
    $afterReply = ConvertTo-M4CameraReply ([string](Get-M4MetricValue $shot "camera_after")) "check"
    if (-not $afterReply.ok) { $gaps += "截图后相机回读失败 $name：$($afterReply.reason)" }
  }
  return $gaps
}

function Get-M4FormationGaps {
  param($Report)
  $gaps = @()
  $formation = Get-M4MetricValue $Report "formation"
  if ($null -eq $formation) { return @("缺少集结指标 formation") }
  foreach ($field in @("spawned", "departed", "enabled")) {
    $value = ConvertTo-M4Integer (Get-M4MetricValue $formation $field)
    if ($null -eq $value -or $value -ne 100) { $gaps += "集结 $field=$value/100" }
  }
  $capacity = ConvertTo-M4Integer (Get-M4MetricValue $formation "capacity")
  if ($null -eq $capacity -or $capacity -lt 100) { $gaps += "集结容量指标异常 capacity=$capacity" }
  $times = @()
  foreach ($field in @("formed8", "formed32", "formed64", "formed100", "formed")) {
    if (-not (Test-M4MetricNumber $formation $field 0 -Positive)) { $gaps += "集结缺少耗时 $field" }
    else { $times += [double](ConvertTo-M4Number (Get-M4MetricValue $formation $field)) }
  }
  if ($times.Count -eq 5) {
    for ($index = 1; $index -lt $times.Count; $index++) {
      if ($times[$index] + 0.001 -lt $times[$index - 1]) { $gaps += "集结耗时顺序倒挂"; break }
    }
  }
  if (-not (Test-M4MetricNumber $formation "aim_wait" 0) -and -not (Test-M4MetricNumber $formation "aimWait" 0)) {
    $gaps += "集结缺少自瞄等待耗时 aim_wait"
  }
  $observer = [string](Get-M4MetricValue $formation "observer")
  if (-not $observer -or $observer -eq "none") { $gaps += "集结缺少观察端标识" }
  return $gaps
}

function Get-M4OutcomeGaps {
  param($Result)
  $gaps = @()
  if ($null -eq $Result) { return @("缺少整窗 result 总账") }
  $minimums = [ordered]@{
    chests = 1; chestContest = 1; treeBlocks = 1; gateBlocks = 1
    godlike = 1; godlikeGateIn = 1; godlikeCenter = 1; godlikeGateOut = 1
    reviveAccepted = 1; reviveRespawned = 1; reviveRedeparted = 1
    repairs = 1; igniteHits = 1; ammoSelected = 1; reserves = 10
  }
  foreach ($field in $minimums.Keys) {
    $value = ConvertTo-M4Number (Get-M4MetricValue $Result $field)
    if ($null -eq $value) { $gaps += "result 缺少字段 $field" }
    elseif ($value -lt $minimums[$field]) {
      if ($field -eq "chests") { $gaps += "未实测宝箱争抢（chests=$value）" }
      elseif ($field -eq "chestContest") { $gaps += "未实测同批宝箱争抢（chestContest=$value）" }
      elseif ($field -eq "treeBlocks") { $gaps += "未实测树干遮挡（treeBlocks=$value）" }
      elseif ($field -eq "gateBlocks") { $gaps += "未实测港门力场拦截（gateBlocks=$value）" }
      elseif ($field -eq "godlike") { $gaps += "未实测触发十杀（godlike=$value），maxStreak=$((Get-M4MetricValue $Result 'maxStreak'))" }
      elseif ($field -eq "godlikeGateIn") { $gaps += "十杀船未实测过门入港（godlikeGateIn=$value）" }
      elseif ($field -eq "godlikeCenter") { $gaps += "十杀船未实测进入港心（godlikeCenter=$value）" }
      elseif ($field -eq "godlikeGateOut") { $gaps += "十杀船未实测过门出港（godlikeGateOut=$value）" }
      elseif ($field -eq "reviveAccepted") { $gaps += "未实测已受理复活（reviveAccepted=$value）" }
      elseif ($field -eq "reviveRespawned") { $gaps += "未实测已受理复活后的复生（reviveRespawned=$value）" }
      elseif ($field -eq "reviveRedeparted") { $gaps += "未实测复活后再次出港（reviveRedeparted=$value）" }
      elseif ($field -eq "repairs") { $gaps += "未收到受理的损管 repair（repairs=$value）" }
      elseif ($field -eq "igniteHits") { $gaps += "未实测点燃命中（igniteHits=$value，igniteTicks=$((Get-M4MetricValue $Result 'igniteTicks'))）" }
      elseif ($field -eq "ammoSelected") { $gaps += "未实测切到点燃弹药 5（ammoSelected=$value，ammoOwned=$((Get-M4MetricValue $Result 'ammoOwned'))）" }
      elseif ($field -eq "reserves") { $gaps += "候补机器人仅入场 $value/10（$((Get-M4MetricValue $Result 'reserveBlocked'))）" }
    }
  }
  $godlike = ConvertTo-M4Number (Get-M4MetricValue $Result "godlike")
  $maxStreak = ConvertTo-M4Number (Get-M4MetricValue $Result "maxStreak")
  if ($null -ne $godlike -and $godlike -ge 1 -and ($null -eq $maxStreak -or $maxStreak -lt 10)) {
    $gaps += "godlike=$godlike 与 maxStreak=$((Get-M4MetricValue $Result 'maxStreak')) 不一致"
  }
  $godlikeGateIn = ConvertTo-M4Number (Get-M4MetricValue $Result "godlikeGateIn")
  $godlikeCenter = ConvertTo-M4Number (Get-M4MetricValue $Result "godlikeCenter")
  $godlikeGateOut = ConvertTo-M4Number (Get-M4MetricValue $Result "godlikeGateOut")
  if ($null -ne $godlikeGateIn -and $null -ne $godlikeCenter -and $godlikeGateIn -lt $godlikeCenter) {
    $gaps += "十杀过门计数倒挂：gateIn=$godlikeGateIn < center=$godlikeCenter"
  }
  if ($null -ne $godlikeCenter -and $null -ne $godlikeGateOut -and $godlikeCenter -lt $godlikeGateOut) {
    $gaps += "十杀过门计数倒挂：center=$godlikeCenter < gateOut=$godlikeGateOut"
  }
  $chests = ConvertTo-M4Number (Get-M4MetricValue $Result "chests")
  $chestContest = ConvertTo-M4Number (Get-M4MetricValue $Result "chestContest")
  if ($null -ne $chests -and $null -ne $chestContest -and $chestContest -gt $chests) {
    $gaps += "同批争抢数超过宝箱领取数：chestContest=$chestContest > chests=$chests"
  }
  $reviveReq = ConvertTo-M4Number (Get-M4MetricValue $Result "reviveReq")
  $reviveRejected = ConvertTo-M4Number (Get-M4MetricValue $Result "reviveRejected")
  $reviveAccepted = ConvertTo-M4Number (Get-M4MetricValue $Result "reviveAccepted")
  $reviveRespawned = ConvertTo-M4Number (Get-M4MetricValue $Result "reviveRespawned")
  $reviveRedeparted = ConvertTo-M4Number (Get-M4MetricValue $Result "reviveRedeparted")
  $respawns = ConvertTo-M4Number (Get-M4MetricValue $Result "respawns")
  if ($null -ne $reviveReq -and $null -ne $reviveAccepted -and $null -ne $reviveRejected -and
      ($reviveAccepted + $reviveRejected) -gt $reviveReq) {
    $gaps += "复活回执超过请求：accepted=$reviveAccepted + rejected=$reviveRejected > req=$reviveReq"
  }
  if ($null -ne $reviveAccepted -and $null -ne $reviveRespawned -and $reviveRespawned -gt $reviveAccepted) {
    $gaps += "复生数超过已受理复活：respawned=$reviveRespawned > accepted=$reviveAccepted"
  }
  if ($null -ne $reviveRespawned -and $null -ne $reviveRedeparted -and $reviveRedeparted -gt $reviveRespawned) {
    $gaps += "复活后再出港数超过复生数：redeparted=$reviveRedeparted > respawned=$reviveRespawned"
  }
  if ($null -ne $respawns -and $null -ne $reviveRespawned -and $reviveRespawned -gt $respawns) {
    $gaps += "已受理复活复生数超过整窗复生：respawned=$reviveRespawned > respawns=$respawns"
  }
  return $gaps
}

function Get-M4SegmentGaps {
  param($Segments)
  $gaps = @()
  $list = @($Segments)
  if ($list.Count -ne 60) { $gaps += "分段指标仅 $($list.Count)/60 段"; return $gaps }
  for ($index = 0; $index -lt $list.Count; $index++) {
    $segment = $list[$index]
    $label = "第 $($index + 1) 段"
    $missing = Get-M4MetricValue $segment "missing_fields"
    if ($null -ne $missing -and @($missing).Count -gt 0) {
      $gaps += "$label 缺业务字段 $(@($missing) -join ',')"
    }
    foreach ($field in $script:M4SegmentRequiredFields) {
      $value = Get-M4MetricValue $segment $field
      if ($null -eq $value -or "$value" -eq "") { $gaps += "$label 缺业务字段 $field" }
      elseif (-not (Test-M4MetricNumber $segment $field 0)) { $gaps += "$label 业务字段非法 $field=$value" }
    }
    if (-not (Test-M4MetricNumber $segment "acceptedFires" 0 -Positive)) { $gaps += "$label 缺服务端受理开火" }
    if (-not (Test-M4MetricNumber $segment "shipToShipHits" 0 -Positive)) { $gaps += "$label 缺舰对舰命中" }
  }
  return $gaps
}

function Get-M4PerformanceGaps {
  param($Report)
  $gaps = @()
  if ($null -eq $Report) { return @("缺少报告，无法核对性能指标") }
  $segments = @(Get-M4MetricValue $Report "segments")
  if ($segments.Count -ne 60) { $gaps += "分段指标仅 $($segments.Count)/60 段" }
  for ($index = 0; $index -lt $segments.Count; $index++) {
    $segment = $segments[$index]
    $label = "第 $($index + 1) 段"
    $server = Get-M4MetricValue $segment "server"
    if ($null -eq $server) { $gaps += "$label 缺服务端性能指标" }
    else {
      foreach ($field in @("step_samples", "battle_samples")) {
        if (-not (Test-M4MetricNumber $server $field 0 -Positive)) { $gaps += "$label 缺服务端 $field" }
      }
      foreach ($field in @("step_p95_ms", "step_max_ms", "battle_p95_ms", "battle_max_ms")) {
        if (-not (Test-M4MetricNumber $server $field 0)) { $gaps += "$label 缺服务端 $field" }
      }
    }
    $editor = Get-M4MetricValue $segment "editor"
    if (-not (Test-M4MetricNumber $editor "private_memory_bytes" 0 -Positive)) {
      $gaps += "$label 缺编辑器进程内存指标"
    }
    $client = Get-M4MetricValue $segment "client"
    if ($null -eq $client) { $gaps += "$label 缺客户端帧耗指标"; continue }
    foreach ($field in @("duration_s", "sample_count", "avg_fps", "low1_fps", "max_frame_ms", "render_samples", "render_fps_avg", "render_fps_min", "lua_kib", "lua_start_kib")) {
      if (-not (Test-M4MetricNumber $client $field 0 -Positive)) { $gaps += "$label 缺客户端 $field" }
    }
    if (-not (Test-M4MetricNumber $client "over_50ms_count" 0)) { $gaps += "$label 缺客户端 over_50ms_count" }
    $missing = Get-M4MetricValue $client "missing_fields"
    if (-not (Test-M4EmptyCollection $missing)) { $gaps += "$label 客户端指标字段缺失" }
  }
  $result = Get-M4MetricValue $Report "result"
  if ($null -eq $result) { $gaps += "缺少整窗服务端性能总账 result" }
  else {
    foreach ($field in @("stepN", "battleN")) {
      if (-not (Test-M4MetricNumber $result $field 0 -Positive)) { $gaps += "整窗缺少服务端 $field" }
    }
    foreach ($field in @("stepP95", "stepMax", "battleP95", "battleMax")) {
      if (-not (Test-M4MetricNumber $result $field 0)) { $gaps += "整窗缺少服务端 $field" }
    }
    foreach ($field in @(
      "fires", "firesRejected", "cannon", "torpedo", "shipHits", "selfHits", "nonRosterHits",
      "igniteHits", "igniteTicks", "respawns", "redepartures", "reviveReq", "reviveRejected",
      "repairReq", "repairRejected", "purchaseReq", "selectReq", "ammoOwned", "ammoSelected",
      "chests", "bottles", "kills", "maxStreak", "godlike", "gateIn", "gateOut", "reserves",
      "spawned", "departed", "enabled", "elapsed"
    )) {
      if (-not (Test-M4MetricNumber $result $field 0)) { $gaps += "整窗总账缺少字段 $field" }
    }
  }
  $clientTotal = Get-M4MetricValue $Report "client_perf"
  if ($null -eq $clientTotal) { $gaps += "缺少客户端整轮性能指标 client_perf" }
  else {
    $runtime = Get-M4MetricValue $Report "runtime"
    $clientRuntime = Get-M4MetricValue $runtime "client"
    $expectedRun = [string](Get-M4MetricValue $clientRuntime "run")
    if (-not $expectedRun -or [string](Get-M4MetricValue $clientTotal "run") -cne $expectedRun) {
      $gaps += "客户端整轮性能运行号缺失或不匹配"
    }
    foreach ($field in @("duration_s", "sample_count", "avg_fps", "low1_fps", "max_frame_ms", "render_samples", "render_fps_avg", "render_fps_min", "lua_kib", "lua_start_kib")) {
      if (-not (Test-M4MetricNumber $clientTotal $field 0 -Positive)) { $gaps += "客户端整轮缺少 $field" }
    }
    if (-not (Test-M4MetricNumber $clientTotal "over_50ms_count" 0)) { $gaps += "客户端整轮缺少 over_50ms_count" }
    $missing = Get-M4MetricValue $clientTotal "missing_fields"
    if (-not (Test-M4EmptyCollection $missing)) { $gaps += "客户端整轮指标字段缺失" }
  }
  return $gaps
}

function Test-M4EmptyCollection {
  param($Value)
  if ($null -eq $Value) { return $true }
  if ($Value -is [string]) { return $Value.Length -eq 0 }
  if ($Value -is [System.Collections.IDictionary]) { return $Value.Count -eq 0 }
  if ($Value -is [System.Collections.IEnumerable]) { return @($Value).Count -eq 0 }
  if ($Value -is [System.Management.Automation.PSCustomObject]) {
    return @($Value.PSObject.Properties).Count -eq 0
  }
  return $false
}

function ConvertTo-M4Count {
  param($Value)
  if ($null -eq $Value) { return 0 }
  if ($Value -is [string]) {
    $number = ConvertTo-M4Number $Value
    if ($null -eq $number) { throw "差异计数不是数字：$Value" }
    return [int]$number
  }
  if ($Value -is [System.Collections.IEnumerable]) { return @($Value).Count }
  if ($Value -is [System.Management.Automation.PSCustomObject]) {
    if (@($Value.PSObject.Properties).Count -eq 0) { return 0 }
    return 1
  }
  return [int]$Value
}

function Get-M4ChangelistSummary {
  param($Response, [string]$Label)
  if (-not $Response -or $Response.ExitCode -ne 0 -or -not $Response.Data -or -not ($Response.Data.ok -eq $true)) {
    throw "$Label 未返回成功的 JSON 回执"
  }
  $payload = $Response.Data.data
  if (-not $payload) { $payload = $Response.Data }
  if ([string](Get-M4MetricValue $payload "channel") -eq "offline") {
    throw "$Label 走离线地图目录，无法确认编辑器内代码"
  }
  $changeSet = $null
  if ($payload) {
    if (Get-M4MetricValue $payload "changelist") { $changeSet = Get-M4MetricValue $payload "changelist" }
    elseif ($null -ne (Get-M4MetricValue $payload "differs")) { $changeSet = $payload }
  }
  $changeNames = @()
  if ($changeSet -is [System.Collections.IDictionary]) { $changeNames = @($changeSet.Keys) }
  elseif ($changeSet) { $changeNames = @($changeSet.PSObject.Properties.Name) }
  if (-not $changeSet -or $changeNames.Count -eq 0) {
    throw "$Label 未收到绑定宿主与编辑器的代码差异清单"
  }
  if ($changeSet -is [System.Collections.IDictionary]) {
    foreach ($key in @("differs", "only-on-map", "only-local")) {
      if (-not $changeSet.Contains($key)) { throw "$Label 代码差异清单缺少字段 $key" }
      if ($null -eq $changeSet[$key]) { throw "$Label 代码差异清单字段 $key 为空" }
    }
    $differs = ConvertTo-M4Count $changeSet["differs"]
    $mapOnly = ConvertTo-M4Count $changeSet["only-on-map"]
    $localOnly = ConvertTo-M4Count $changeSet["only-local"]
    $unchanged = if ($changeSet.Contains("unchanged")) { ConvertTo-M4Count $changeSet["unchanged"] } else { $null }
  } else {
    $properties = $changeSet.PSObject.Properties
    foreach ($key in @("differs", "only-on-map", "only-local")) {
      $property = $properties[$key]
      if (-not $property) { throw "$Label 代码差异清单缺少字段 $key" }
      if ($null -eq $property.Value) { throw "$Label 代码差异清单字段 $key 为空" }
    }
    $differs = ConvertTo-M4Count $properties["differs"].Value
    $mapOnly = ConvertTo-M4Count $properties["only-on-map"].Value
    $localOnly = ConvertTo-M4Count $properties["only-local"].Value
    $unchangedProp = $properties["unchanged"]
    $unchanged = if ($unchangedProp) { ConvertTo-M4Count $unchangedProp.Value } else { $null }
  }
  return [ordered]@{
    differs = $differs
    'only-on-map' = $mapOnly
    'only-local' = $localOnly
    total = $differs + $mapOnly + $localOnly
    unchanged = $unchanged
  }
}

function Test-M4PushDryRunReceipt {
  param($Response, [string]$Label = "")
  if (-not $Response -or $Response.ExitCode -ne 0 -or -not $Response.Data -or -not ($Response.Data.ok -eq $true)) {
    return $false
  }
  $payload = Get-M4MetricValue $Response.Data "data"
  if (-not $payload) { return $false }
  if (-not ((Get-M4MetricValue $payload "dry_run") -eq $true)) { return $false }
  if (-not (Test-M4EmptyCollection (Get-M4MetricValue $payload "items"))) { return $false }
  if (-not (Test-M4EmptyCollection (Get-M4MetricValue $payload "deletions_skipped"))) { return $false }
  return $true
}

function Get-M4CodeReviewGaps {
  param($Review)
  $gaps = @()
  if ($null -eq $Review) { return @("缺少代码审阅回执 code_review") }
  foreach ($key in @("pre_deploy", "post_deploy", "pre_restore", "post_restore")) {
    $entry = Get-M4MetricValue $Review $key
    if ($null -eq $entry) { $gaps += "缺少代码审阅 $key"; continue }
    $errorText = [string](Get-M4MetricValue $entry "error")
    if ($errorText) { $gaps += "代码审阅 $key 失败：$errorText"; continue }
    if ((Get-M4MetricValue $entry "push_dry_run_reviewed") -ne $true) {
      $gaps += "代码审阅 $key 未通过 code push --dry-run --show-diff"
    }
    $total = ConvertTo-M4Number (Get-M4MetricValue $entry "code_diff_total")
    if ($null -eq $total -or $total -ne 0) {
      $gaps += "代码审阅 $key 的 code diff 差异数不为 0：$total"
    }
    $diff = Get-M4MetricValue $entry "code_diff"
    if ($null -eq $diff) {
      $gaps += "代码审阅 $key 缺少 code_diff 明细"
    } else {
      $sum = 0
      $sumOk = $true
      foreach ($field in @("differs", "only-on-map", "only-local")) {
        if (-not (Test-M4MetricNumber $diff $field 0)) {
          $gaps += "代码审阅 $key 的 code_diff 缺少 $field"
          $sumOk = $false
        } else {
          $sum += [double](ConvertTo-M4Number (Get-M4MetricValue $diff $field))
        }
      }
      if ($sumOk -and $null -ne $total -and [double]$total -ne $sum) {
        $gaps += "代码审阅 $key 的 code_diff 合计 $sum 与 code_diff_total=$total 不一致"
      }
    }
  }
  return $gaps
}

function Get-M4RestoreGaps {
  param($Restore, $Review)
  $gaps = @()
  if ($null -eq $Restore) { return @("缺少恢复回执 restore") }
  $restoreError = [string](Get-M4MetricValue $Restore "error")
  if ($restoreError) { $gaps += "恢复回执报错：$restoreError" }
  if ((Get-M4MetricValue $Restore "editor_verified") -ne $true) {
    $gaps += "恢复未取得 editor_verified=true"
  }
  $diffTotal = ConvertTo-M4Number (Get-M4MetricValue $Restore "code_diff_total")
  if ($null -eq $diffTotal -or $diffTotal -ne 0) {
    $gaps += "恢复后绑定宿主与编辑器仍有代码差异 code_diff_total=$diffTotal"
  }
  if ((Get-M4MetricValue $Restore "push_dry_run_reviewed") -ne $true) {
    $gaps += "恢复后 code push --dry-run --show-diff 审阅未通过"
  }
  $post = $null
  if ($Review) { $post = Get-M4MetricValue $Review "post_restore" }
  if ($null -eq $post) { $gaps += "缺少恢复后代码审阅回执 post_restore" }
  else {
    $postError = [string](Get-M4MetricValue $post "error")
    if ($postError) { $gaps += "恢复后代码审阅失败：$postError" }
    if ((Get-M4MetricValue $post "push_dry_run_reviewed") -ne $true) {
      $gaps += "恢复后 code push --dry-run --show-diff 审阅未通过"
    }
    $postDiff = ConvertTo-M4Number (Get-M4MetricValue $post "code_diff_total")
    if ($null -eq $postDiff -or $postDiff -ne 0) {
      $gaps += "恢复后代码审阅仍有差异 code_diff_total=$postDiff"
    }
  }
  return $gaps
}

function Get-M4TargetedOutcomeGaps {
  param($Report)
  $gaps = @()
  if ($null -eq $Report) { return @("缺少定向报告") }
  $result = Get-M4MetricValue $Report "result"
  if ($null -eq $result) { return @("缺少定向 result 总账") }
  if ([string](Get-M4MetricValue $result "targeted") -ne "true") { $gaps += "不是定向补充窗口" }
  if ([string](Get-M4MetricValue $result "targetedStage") -ne "done") {
    $gaps += "定向对局未完成 stage=$((Get-M4MetricValue $result 'targetedStage')) error=$((Get-M4MetricValue $result 'targetedError'))"
  }
  if ([string](Get-M4MetricValue $result "targetedError") -ne "none") {
    $gaps += "定向对局错误 $((Get-M4MetricValue $result 'targetedError'))"
  }
  $minimums = [ordered]@{
    targetedRoster = 17; godlike = 1; maxStreak = 10; kills = 10
    godlikeGateIn = 1; godlikeCenter = 1; godlikeGateOut = 1
    targetedAceAuthorityStreak = 10; targetedAceBoardStreak = 10; targetedAceAuthorityMaxStreak = 10
    targetedAceBoardKills = 10; targetedBoardAceKills = 10
    targetedAimEnabled = 1; targetedAimSelections = 1
    targetedHarborAimBlocks = 1; targetedHarborFiresAccepted = 0
    targetedVictimStreakAtFive = 5; targetedStreakBroadcastMax = 10
    targetedBoardGodlikeBroadcasts = 1; targetedGodlikeBroadcasts = 1
    targetedStreakBroadcasts = 1; targetedKillBroadcasts = 1
    targetedShutdownBroadcasts = 1; targetedShutdownEndedStreak = 5
    targetedDualBroadcasts = 1; targetedObserverBroadcasts = 1; targetedObserverDualBroadcasts = 1
  }
  foreach ($field in $minimums.Keys) {
    $value = ConvertTo-M4Number (Get-M4MetricValue $result $field)
    if ($null -eq $value) { $gaps += "定向 result 缺少字段 $field" }
    elseif ($value -lt $minimums[$field]) { $gaps += "定向 $field=$value 低于要求 $($minimums[$field])" }
  }
  $harborAccepted = ConvertTo-M4Number (Get-M4MetricValue $result "targetedHarborFiresAccepted")
  if ($null -ne $harborAccepted -and $harborAccepted -ne 0) {
    $gaps += "十杀船在港内仍被受理开火 accepted=$harborAccepted"
  }
  foreach ($field in @("targetedBoardHook", "targetedAimHook", "targetedAceRedName")) {
    if ([string](Get-M4MetricValue $result $field) -ne "true") { $gaps += "定向 $field 不为 true" }
  }
  $boardTitle = [string](Get-M4MetricValue $result "targetedAceBoardTitle")
  if ($boardTitle -ne "超神") { $gaps += "十杀船未取得连杀榜超神称号 boardTitle=$boardTitle" }
  $shipTitles = [string](Get-M4MetricValue $result "targetedAceShipTitles")
  if ($shipTitles -notmatch "超神") { $gaps += "十杀船舰船称号未含超神：$shipTitles" }
  $shutdownVictim = [string](Get-M4MetricValue $result "targetedShutdownVictim")
  $victimPlayerId = [string](Get-M4MetricValue $result "targetedVictimPlayerId")
  if (-not $victimPlayerId -or $victimPlayerId -eq "none" -or $shutdownVictim -cne $victimPlayerId) {
    $gaps += "双广播终结对象不是五连杀受击船 victim=$shutdownVictim expected=$victimPlayerId"
  }
  $gateIn = ConvertTo-M4Number (Get-M4MetricValue $result "godlikeGateIn")
  $center = ConvertTo-M4Number (Get-M4MetricValue $result "godlikeCenter")
  $gateOut = ConvertTo-M4Number (Get-M4MetricValue $result "godlikeGateOut")
  if ($null -ne $gateIn -and $null -ne $center -and $gateIn -lt $center) { $gaps += "十杀过门计数倒挂 gateIn<center" }
  if ($null -ne $center -and $null -ne $gateOut -and $center -lt $gateOut) { $gaps += "十杀过门计数倒挂 center<gateOut" }
  foreach ($field in @("stepN", "battleN")) {
    if (-not (Test-M4MetricNumber $result $field 0 -Positive)) { $gaps += "定向 result 缺性能字段 $field" }
  }
  foreach ($field in @("stepP95", "stepMax", "battleP95", "battleMax")) {
    if (-not (Test-M4MetricNumber $result $field 0)) { $gaps += "定向 result 缺性能字段 $field" }
  }
  $client = Get-M4MetricValue $Report "client_perf"
  if ($null -eq $client) { $gaps += "缺少定向客户端性能 client_perf" }
  else {
    $expectedRun = [string](Get-M4MetricValue (Get-M4MetricValue (Get-M4MetricValue $Report "runtime") "client") "run")
    if (-not $expectedRun -or [string](Get-M4MetricValue $client "run") -cne $expectedRun) {
      $gaps += "定向客户端性能运行号缺失或不匹配"
    }
    foreach ($field in @("duration_s", "sample_count", "avg_fps", "low1_fps", "max_frame_ms", "render_samples", "render_fps_avg", "render_fps_min", "lua_kib", "lua_start_kib")) {
      if (-not (Test-M4MetricNumber $client $field 0 -Positive)) { $gaps += "定向 client_perf 缺 $field" }
    }
    if (-not (Test-M4MetricNumber $client "over_50ms_count" 0)) { $gaps += "定向 client_perf 缺 over_50ms_count" }
    if (-not (Test-M4EmptyCollection (Get-M4MetricValue $client "missing_fields"))) { $gaps += "定向 client_perf 字段缺失" }
  }
  return $gaps
}

if ($SelfTest) {
  $sample = "local TEST_GATE_MODE = runtime.DEFAULT_TEST_GATE_MODE`n"
  $disabled = Update-M4StageMainText $sample
  if ($disabled.applied -or $disabled.text -ne $sample -or $disabled.mode -ne "production") {
    throw "SelfTest: 未显式传 -TestGate 时不得改写 main"
  }
  $enabled = Update-M4StageMainText $sample -TestGate
  if (-not $enabled.applied -or $enabled.mode -ne "test" -or $enabled.text -notmatch 'TEST_GATE_MODE = "test"') {
    throw "SelfTest: -TestGate 隔离门禁开关失效"
  }
  $anchorMissing = $false
  try { Update-M4StageMainText "return {}" -TestGate | Out-Null } catch { $anchorMissing = $true }
  if (-not $anchorMissing) { throw "SelfTest: 门禁锚点缺失未拒绝" }
  $goodRestoreCam = ConvertTo-M4CameraReply "M4_CAM ok=1 action=restore saved=1 mode_ok=1 tracking_ok=1 camera_type_ok=1 cframe_ok=1 user_rotate_ok=1 cframe_required=1 cframe_pos_err=0.0100 cframe_look_dot=0.999900" "restore"
  if (-not $goodRestoreCam.ok) { throw "SelfTest: 有效相机恢复回读被拒绝" }
  $followRestoreCam = ConvertTo-M4CameraReply "M4_CAM ok=1 action=restore saved=1 mode_ok=1 tracking_ok=1 camera_type_ok=1 cframe_ok=0 user_rotate_ok=1 cframe_required=0 cframe_pos_err=1.0000 cframe_look_dot=0.100000" "restore"
  if (-not $followRestoreCam.ok) { throw "SelfTest: 跟随相机恢复不要求 CFrame 精确时被误判失败" }
  foreach ($badRestoreLine in @(
    "M4_CAM ok=1 action=restore saved=1 mode_ok=0 tracking_ok=1 camera_type_ok=1 cframe_ok=1 user_rotate_ok=1 cframe_pos_err=0.0100 cframe_look_dot=0.999900",
    "M4_CAM ok=1 action=restore saved=1 mode_ok=1 tracking_ok=1 cframe_ok=0 cframe_pos_err=0.2000 cframe_look_dot=0.999900",
    "M4_CAM ok=1 action=restore saved=1 mode_ok=1 tracking_ok=1 cframe_ok=1 cframe_pos_err=0.0100 cframe_look_dot=0.800000",
    "M4_CAM ok=1 action=restore saved=1 mode_ok=1 tracking_ok=1 camera_type_ok=0 cframe_ok=1 user_rotate_ok=1 cframe_required=1",
    "M4_CAM ok=1 action=restore saved=1 mode_ok=1 tracking_ok=1 camera_type_ok=1 cframe_ok=1 user_rotate_ok=0 cframe_required=1",
    "M4_CAM ok=1 action=restore saved=1 mode_ok=1 tracking_ok=1 cframe_required=1",
    "M4_CAM ok=1 action=restore mode_ok=1 tracking_ok=1"
  )) {
    if ((ConvertTo-M4CameraReply $badRestoreLine "restore").ok) {
      throw "SelfTest: 无效相机恢复回读被误判通过 $badRestoreLine"
    }
  }
  $goodCam = ConvertTo-M4CameraReply "M4_CAM ok=1 action=set mode_ok=1 tracking_none=1 camera_type_ok=1 user_rotate_ok=1 pos_err=0.0100 look_dot=0.999900" "set"
  if (-not $goodCam.ok) { throw "SelfTest: 有效相机回读被拒绝" }
  foreach ($badLine in @(
    "M4_CAM ok=0 action=set reason=no_camera",
    "M4_CAM ok=1 action=set mode_ok=0 tracking_none=1 pos_err=0.0100 look_dot=0.999900",
    "M4_CAM ok=1 action=set mode_ok=1 tracking_none=1 pos_err=0.2500 look_dot=0.999900",
    "M4_CAM ok=1 action=set mode_ok=1 tracking_none=0 pos_err=0.0100 look_dot=0.999900",
    "M4_CAM ok=1 action=set mode_ok=1 tracking_none=1 camera_type_ok=0 pos_err=0.0100 look_dot=0.999900",
    "M4_CAM ok=1 action=set mode_ok=1 tracking_none=1 user_rotate_ok=0 pos_err=0.0100 look_dot=0.999900",
    "M4_CAM ok=1 action=set mode_ok=1 tracking_none=1 pos_err=0.0100 look_dot=0.999900",
    "M4_CAM ok=1 action=set mode_ok=1 tracking_none=1 camera_type_ok=1 pos_err=0.0100 look_dot=0.999900"
  )) {
    if ((ConvertTo-M4CameraReply $badLine "set").ok) { throw "SelfTest: 无效相机回读被误判通过 $badLine" }
  }
  $plan = Get-M4ShotPlan ([ordered]@{ gateX = "-18"; gateZ = "205.5"; chestX = "0"; chestZ = "0" })
  $goodShot = [ordered]@{
    key = "p1_far"; name = "01-phase1-far"; valid = $true; reason_code = "FRAME_VALID"
    sha256 = ("A" * 64); camera_ok = $true; camera = "M4_CAM ok=1 action=set mode_ok=1 tracking_none=1 camera_type_ok=1 user_rotate_ok=1 pos_err=0.0100 look_dot=0.999900"
    camera_check = "M4_CAM ok=1 action=check mode_ok=1 tracking_none=1 camera_type_ok=1 user_rotate_ok=1 pos_err=0.0100 look_dot=0.999900"
    camera_after = "M4_CAM ok=1 action=check mode_ok=1 tracking_none=1 camera_type_ok=1 user_rotate_ok=1 pos_err=0.0100 look_dot=0.999900"
  }
  $allGoodShots = @()
  foreach ($expectedShot in $plan) {
    $allGoodShots += [ordered]@{
      key = $expectedShot.key; name = $expectedShot.name; valid = $true; reason_code = "FRAME_VALID"
      sha256 = ("A" * 64); camera_ok = $true
      camera = $goodShot.camera; camera_check = $goodShot.camera_check; camera_after = $goodShot.camera_after
    }
  }
  if ((Get-M4ShotGaps $allGoodShots $plan).Count -ne 0) {
    throw "SelfTest: 完整截图与相机证据被误判失败"
  }
  $shotGaps = Get-M4ShotGaps @($goodShot) $plan
  if ($shotGaps.Count -lt 6) { throw "SelfTest: 缺少截图或相机未通过时仍放行" }
  $badShot = [ordered]@{}
  foreach ($entry in $goodShot.GetEnumerator()) { $badShot[$entry.Key] = $entry.Value }
  $badShot.camera_ok = $false
  if ((Get-M4ShotGaps @($goodShot, $badShot) $plan | Where-Object { $_ -match "p1_far" }).Count -eq 0) {
    throw "SelfTest: 无效相机截图被误判通过"
  }
  if ((Get-M4PerformanceGaps ([ordered]@{ segments = @() })).Count -eq 0) {
    throw "SelfTest: 缺指标报告被误判通过"
  }
  $validFormation = [ordered]@{
    spawned = 100; departed = 100; enabled = 100; capacity = 111
    formed8 = 1; formed32 = 2; formed64 = 3; formed100 = 4; formed = 5; aim_wait = 0; observer = "obs"
  }
  if ((Get-M4FormationGaps ([ordered]@{ formation = $validFormation })).Count -ne 0) {
    throw "SelfTest: 完整集结指标被误判缺失"
  }
  $validResult = [ordered]@{
    chests = "1"; chestContest = "1"; treeBlocks = "1"; gateBlocks = "1"
    godlike = "1"; maxStreak = "12"; godlikeGateIn = "1"; godlikeCenter = "1"; godlikeGateOut = "1"
    reviveReq = "5"; reviveRejected = "0"; reviveAccepted = "4"; reviveRespawned = "4"; reviveRedeparted = "2"
    respawns = "4"; repairs = "1"; igniteHits = "1"; igniteTicks = "3"; ammoSelected = "1"; ammoOwned = "5"
    reserves = "10"; reserveBlocked = "none"
  }
  if ((Get-M4OutcomeGaps $validResult).Count -ne 0) { throw "SelfTest: 完整业务字段被误判缺失" }
  $badStreak = [ordered]@{}
  foreach ($entry in $validResult.GetEnumerator()) { $badStreak[$entry.Key] = $entry.Value }
  $badStreak.maxStreak = "9"
  if ((Get-M4OutcomeGaps $badStreak).Count -eq 0) { throw "SelfTest: godlike 与 maxStreak 不一致仍放行" }
  $missingResult = [ordered]@{ godlike = "0"; chests = "0"; repairs = "0"; igniteHits = "0"; ammoSelected = "0"; reserves = "0"; maxStreak = "0"; igniteTicks = "0"; ammoOwned = "0"; reserveBlocked = "none" }
  if ((Get-M4OutcomeGaps $missingResult).Count -lt 6) { throw "SelfTest: 缺少业务字段仍放行" }
  foreach ($newField in $script:M4SegmentRequiredFields) {
    $missingFieldResult = [ordered]@{}
    foreach ($entry in $validResult.GetEnumerator()) {
      if ($entry.Key -ne $newField) { $missingFieldResult[$entry.Key] = $entry.Value }
    }
    if ((Get-M4OutcomeGaps $missingFieldResult | Where-Object { $_ -match "缺少字段 $newField" }).Count -eq 0) {
      throw "SelfTest: 整窗缺字段 $newField 仍放行"
    }
  }
  foreach ($badCase in @(
    @{ field = "godlikeGateIn"; value = "0" },
    @{ field = "godlikeCenter"; value = "0" },
    @{ field = "godlikeGateOut"; value = "0" },
    @{ field = "reviveAccepted"; value = "0" },
    @{ field = "reviveRespawned"; value = "0" },
    @{ field = "reviveRedeparted"; value = "0" },
    @{ field = "chestContest"; value = "0" },
    @{ field = "treeBlocks"; value = "0" },
    @{ field = "gateBlocks"; value = "0" },
    @{ field = "reviveRespawned"; value = "5" },
    @{ field = "reviveRedeparted"; value = "5" },
    @{ field = "reviveAccepted"; value = "6" },
    @{ field = "chestContest"; value = "2" },
    @{ field = "godlikeGateIn"; value = "0"; expectOrder = $true }
  )) {
    $badResult = [ordered]@{}
    foreach ($entry in $validResult.GetEnumerator()) { $badResult[$entry.Key] = $entry.Value }
    $badResult[$badCase.field] = $badCase.value
    if ((Get-M4OutcomeGaps $badResult).Count -eq 0) {
      throw "SelfTest: 非法业务对账未被识别 $($badCase.field)=$($badCase.value)"
    }
  }
  $orderBad = [ordered]@{}
  foreach ($entry in $validResult.GetEnumerator()) { $orderBad[$entry.Key] = $entry.Value }
  $orderBad.godlikeGateIn = "1"; $orderBad.godlikeCenter = "1"; $orderBad.godlikeGateOut = "1"
  $orderBad.godlikeGateOut = "2"
  if ((Get-M4OutcomeGaps $orderBad | Where-Object { $_ -match "十杀过门计数倒挂" }).Count -eq 0) {
    throw "SelfTest: 十杀过门计数倒挂未被识别"
  }
  $partialView = ConvertTo-M4ViewMetrics "M4_VIEW run=cli-test label=total clock=Heartbeat duration_s=1.000000"
  if ($null -eq $partialView -or @($partialView.missing_fields).Count -lt 10) {
    throw "SelfTest: 客户端指标缺字段未被识别"
  }
  $validSegment = [ordered]@{
    acceptedFires = 1; shipToShipHits = 1
    chestContest = 0; treeBlocks = 0; gateBlocks = 0
    reviveAccepted = 0; reviveRespawned = 0; reviveRedeparted = 0
    godlikeGateIn = 0; godlikeGateOut = 0; godlikeCenter = 0
    missing_fields = @()
    server = [ordered]@{ step_samples = 10; step_p95_ms = 1; step_max_ms = 2; battle_samples = 10; battle_p95_ms = 1; battle_max_ms = 2 }
    editor = [ordered]@{ private_memory_bytes = 1024 }
    client = [ordered]@{
      duration_s = 10; sample_count = 100; avg_fps = 60; low1_fps = 30; max_frame_ms = 20
      over_50ms_count = 0; render_samples = 10; render_fps_avg = 60; render_fps_min = 30
      lua_kib = 100; lua_start_kib = 50; missing_fields = @()
    }
  }
  $validSegments = @()
  for ($segIndex = 0; $segIndex -lt 60; $segIndex++) { $validSegments += $validSegment }
  $validPerfReport = [ordered]@{
    segments = $validSegments
    result = [ordered]@{
      stepN = 100; stepP95 = 1; stepMax = 2; battleN = 100; battleP95 = 1; battleMax = 2
      fires = 1; firesRejected = 0; cannon = 1; torpedo = 0; shipHits = 1; selfHits = 0; nonRosterHits = 0
      igniteHits = 1; igniteTicks = 1; respawns = 0; redepartures = 0; reviveReq = 0; reviveRejected = 0
      repairReq = 1; repairRejected = 0; purchaseReq = 0; selectReq = 1; ammoOwned = 1; ammoSelected = 1
      chests = 1; bottles = 0; kills = 1; maxStreak = 12; godlike = 1; gateIn = 0; gateOut = 0
      reserves = 1; spawned = 100; departed = 100; enabled = 100; elapsed = 600
    }
    runtime = [ordered]@{ client = [ordered]@{ run = "cli-test" } }
    client_perf = [ordered]@{
      run = "cli-test"; duration_s = 600; sample_count = 6000; avg_fps = 60; low1_fps = 30
      max_frame_ms = 20; over_50ms_count = 0; render_samples = 600; render_fps_avg = 60
      render_fps_min = 30; lua_kib = 100; lua_start_kib = 50; missing_fields = @()
    }
  }
  $validPerfGaps = @(Get-M4PerformanceGaps $validPerfReport)
  if ($validPerfGaps.Count -ne 0) {
    throw "SelfTest: 完整性能指标被误判缺失 $($validPerfGaps -join '; ')"
  }
  if ((Get-M4SegmentGaps $validSegments).Count -ne 0) {
    throw "SelfTest: 完整 60 段业务字段被误判缺失"
  }
  $missingSegmentFields = [ordered]@{}
  foreach ($entry in $validSegment.GetEnumerator()) {
    if ($entry.Key -ne "chestContest") { $missingSegmentFields[$entry.Key] = $entry.Value }
  }
  $missingSegmentFields.missing_fields = @("chestContest")
  $badSegments = @($missingSegmentFields) + @($validSegments[1..59])
  if ((Get-M4SegmentGaps $badSegments | Where-Object { $_ -match "缺业务字段" }).Count -eq 0) {
    throw "SelfTest: 分段缺业务字段仍放行"
  }
  if ((Get-M4SegmentGaps @($validSegments[0..58])).Count -eq 0) {
    throw "SelfTest: 59/60 段仍放行"
  }
  $zeroFireSegment = [ordered]@{}
  foreach ($entry in $validSegment.GetEnumerator()) { $zeroFireSegment[$entry.Key] = $entry.Value }
  $zeroFireSegment.acceptedFires = 0
  if ((Get-M4SegmentGaps (@($zeroFireSegment) + @($validSegments[1..59]))).Count -eq 0) {
    throw "SelfTest: 分段无受理开火仍放行"
  }
  $validSegment.client.missing_fields = @("avg_fps")
  $missingPerfGaps = @(Get-M4PerformanceGaps $validPerfReport)
  if ($missingPerfGaps.Count -eq 0 -or ($missingPerfGaps -join '; ') -notmatch '客户端指标字段缺失') {
    throw "SelfTest: 客户端指标字段缺失仍放行"
  }
  $validReview = [ordered]@{}
  foreach ($phase in @("pre_deploy", "post_deploy", "pre_restore", "post_restore")) {
    $validReview[$phase] = [ordered]@{
      code_diff = [ordered]@{ differs = 0; 'only-on-map' = 0; 'only-local' = 0; total = 0; unchanged = 10 }
      code_diff_total = 0
      push_dry_run_reviewed = $true
    }
  }
  if ((Get-M4CodeReviewGaps $validReview).Count -ne 0) { throw "SelfTest: 完整代码审阅回执被误判失败" }
  $validRestore = [ordered]@{ editor_verified = $true; code_diff_total = 0; push_dry_run_reviewed = $true }
  if ((Get-M4RestoreGaps $validRestore $validReview).Count -ne 0) { throw "SelfTest: 完整恢复回执被误判失败" }
  $badReview = [ordered]@{}
  foreach ($entry in $validReview.GetEnumerator()) { $badReview[$entry.Key] = $entry.Value }
  $badReview.post_restore = [ordered]@{ code_diff_total = 1; push_dry_run_reviewed = $false }
  if ((Get-M4CodeReviewGaps $badReview).Count -eq 0) { throw "SelfTest: 恢复后代码差异/未审阅仍放行" }
  if ((Get-M4RestoreGaps ([ordered]@{ editor_verified = $true; code_diff_total = 1; push_dry_run_reviewed = $false }) $badReview).Count -eq 0) {
    throw "SelfTest: 无效恢复回执仍放行"
  }
  if ((Get-M4RestoreGaps $validRestore $badReview).Count -eq 0) { throw "SelfTest: 恢复后审阅失败仍放行" }
  $missingPhaseReview = [ordered]@{}
  foreach ($phase in @("pre_deploy", "post_deploy", "post_restore")) { $missingPhaseReview[$phase] = $validReview[$phase] }
  if ((Get-M4CodeReviewGaps $missingPhaseReview).Count -eq 0) { throw "SelfTest: 缺失 pre_restore 审阅仍放行" }
  $missingDiffReview = [ordered]@{}
  foreach ($phase in @("pre_deploy", "post_deploy", "pre_restore", "post_restore")) {
    $missingDiffReview[$phase] = [ordered]@{ code_diff_total = 0; push_dry_run_reviewed = $true }
  }
  if ((Get-M4CodeReviewGaps $missingDiffReview).Count -eq 0) { throw "SelfTest: 缺失 code_diff 明细仍放行" }
  $mismatchReview = [ordered]@{}
  foreach ($phase in @("pre_deploy", "post_deploy", "pre_restore", "post_restore")) {
    $mismatchReview[$phase] = [ordered]@{
      code_diff = [ordered]@{ differs = 1; 'only-on-map' = 0; 'only-local' = 0; total = 0; unchanged = 10 }
      code_diff_total = 0
      push_dry_run_reviewed = $true
    }
  }
  if ((Get-M4CodeReviewGaps $mismatchReview).Count -eq 0) { throw "SelfTest: code_diff 合计不一致仍放行" }
  if ((Get-M4RestoreGaps ([ordered]@{ editor_verified = $false; code_diff_total = 0; push_dry_run_reviewed = $true }) $validReview).Count -eq 0) {
    throw "SelfTest: editor_verified=false 仍放行"
  }
  if ((Get-M4RestoreGaps ([ordered]@{ editor_verified = $true; code_diff_total = 0; push_dry_run_reviewed = $true; error = "boom" }) $validReview).Count -eq 0) {
    throw "SelfTest: 恢复报错仍放行"
  }
  $diffArray = Get-M4ChangelistSummary ([pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{
      ok = $true
      data = [pscustomobject]@{
        channel = "editor"
        changelist = [pscustomobject]@{ differs = @("a"); 'only-on-map' = @("b", "c"); 'only-local' = 2 }
      }
    }
  }) "自测差异数组"
  if ($diffArray.total -ne 5 -or $diffArray.differs -ne 1 -or $diffArray.'only-local' -ne 2) {
    throw "SelfTest: code diff 数组/计数解析错误 $($diffArray | ConvertTo-Json -Compress)"
  }
  $diffCounts = Get-M4ChangelistSummary ([pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{
      ok = $true
      data = [pscustomobject]@{ channel = "editor"; changelist = [ordered]@{ differs = 1; 'only-on-map' = 0; 'only-local' = 3 } }
    }
  }) "自测差异计数"
  if ($diffCounts.total -ne 4 -or $diffCounts.'only-local' -ne 3) { throw "SelfTest: code diff 哈希表计数解析错误" }
  $diffHashUnchanged = Get-M4ChangelistSummary ([pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{
      ok = $true
      data = [pscustomobject]@{ channel = "editor"; changelist = [ordered]@{ differs = 0; 'only-on-map' = 0; 'only-local' = 0; unchanged = 7 } }
    }
  }) "自测哈希表 unchanged"
  if ($diffHashUnchanged.unchanged -ne 7) { throw "SelfTest: code diff 哈希表 unchanged 读取错误" }
  $diffEmptyArrays = Get-M4ChangelistSummary ([pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{
      ok = $true
      data = [pscustomobject]@{
        channel = "editor"
        changelist = [pscustomobject]@{ differs = @(); 'only-on-map' = @(); 'only-local' = @(); unchanged = 7 }
      }
    }
  }) "自测空数组 diff"
  if ($diffEmptyArrays.total -ne 0 -or $diffEmptyArrays.unchanged -ne 7) {
    throw "SelfTest: code diff 空数组解析错误"
  }
  if ((ConvertTo-M4Count ([pscustomobject]@{})) -ne 0) { throw "SelfTest: 空对象差异计数应为 0" }
  if ((ConvertTo-M4Count ([pscustomobject]@{ name = "a" })) -ne 1) { throw "SelfTest: 单条对象差异计数应为 1" }
  $missingOkRejected = $false
  try {
    Get-M4ChangelistSummary ([pscustomobject]@{
      ExitCode = 0
      Data = [pscustomobject]@{ data = [pscustomobject]@{ channel = "editor"; changelist = [pscustomobject]@{ differs = 0; 'only-on-map' = 0; 'only-local' = 0 } } }
    }) "自测缺少 ok 的 diff" | Out-Null
  } catch { $missingOkRejected = $true }
  if (-not $missingOkRejected) { throw "SelfTest: code diff 缺少 ok=true 仍放行" }
  $validDryRun = [pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ dry_run = $true; items = @(); deletions_skipped = [pscustomobject]@{} } }
  }
  if (-not (Test-M4PushDryRunReceipt $validDryRun "自测 dry-run")) { throw "SelfTest: 有效 push dry-run 回执被拒绝" }
  foreach ($badDryRun in @(
    [pscustomobject]@{ ExitCode = 0; Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ dry_run = $false; items = @(); deletions_skipped = @() } } },
    [pscustomobject]@{ ExitCode = 0; Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ items = @(); deletions_skipped = @() } } },
    [pscustomobject]@{ ExitCode = 0; Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ dry_run = $true; items = @("server/main.lua"); deletions_skipped = @() } } },
    [pscustomobject]@{ ExitCode = 0; Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ dry_run = $true; items = @(); deletions_skipped = @("server/old.lua") } } },
    [pscustomobject]@{ ExitCode = 0; Data = [pscustomobject]@{ ok = $false; data = [pscustomobject]@{ dry_run = $true; items = @(); deletions_skipped = @() } } },
    [pscustomobject]@{ ExitCode = 1; Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ dry_run = $true; items = @(); deletions_skipped = @() } } }
  )) {
    if (Test-M4PushDryRunReceipt $badDryRun "自测无效 dry-run") { throw "SelfTest: 无效 push dry-run 回执被放行" }
  }
  $validAnchorFields = [ordered]@{
    gateX = "0"; gateZ = "0"; chestX = "0"; chestZ = "0"; seaY = "0"
    gateOk = "1"; chestOk = "1"; seaOk = "1"
  }
  if (-not (Test-M4AnchorFields $validAnchorFields)) { throw "SelfTest: 完整海图锚点被误判失败" }
  foreach ($key in @("gateOk", "chestOk", "seaOk")) {
    $badAnchor = [ordered]@{}
    foreach ($entry in $validAnchorFields.GetEnumerator()) { $badAnchor[$entry.Key] = $entry.Value }
    $badAnchor[$key] = "0"
    if (Test-M4AnchorFields $badAnchor) { throw "SelfTest: 缺失 $key 的锚点仍放行" }
  }
  $missingAnchorX = [ordered]@{}
  foreach ($entry in $validAnchorFields.GetEnumerator()) { $missingAnchorX[$entry.Key] = $entry.Value }
  $missingAnchorX.gateX = "none"
  if (Test-M4AnchorFields $missingAnchorX) { throw "SelfTest: 缺失坐标值的锚点仍放行" }
  $offlineRejected = $false
  try {
    Get-M4ChangelistSummary ([pscustomobject]@{
      ExitCode = 0
      Data = [pscustomobject]@{
        ok = $true
        data = [pscustomobject]@{ channel = "offline"; changelist = [pscustomobject]@{ differs = 0; 'only-on-map' = 0; 'only-local' = 0 } }
      }
    }) "自测离线 diff" | Out-Null
  } catch { $offlineRejected = $true }
  if (-not $offlineRejected) { throw "SelfTest: 离线 code diff 被误判为编辑器已同步" }
  $missingDiffField = $false
  try {
    Get-M4ChangelistSummary ([pscustomobject]@{
      ExitCode = 0
      Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ channel = "editor"; changelist = [pscustomobject]@{ differs = 0; 'only-local' = 0 } } }
    }) "自测缺字段 diff" | Out-Null
  } catch { $missingDiffField = $true }
  if (-not $missingDiffField) { throw "SelfTest: code diff 缺字段仍放行" }
  $nullDiffField = $false
  try {
    Get-M4ChangelistSummary ([pscustomobject]@{
      ExitCode = 0
      Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ channel = "editor"; changelist = [pscustomobject]@{ differs = $null; 'only-on-map' = 0; 'only-local' = 0 } } }
    }) "自测空字段 diff" | Out-Null
  } catch { $nullDiffField = $true }
  if (-not $nullDiffField) { throw "SelfTest: code diff 空字段仍放行" }
  $targetedShotPlan = Get-M4TargetedShotPlan
  if ($targetedShotPlan.Count -ne 7 -or @($targetedShotPlan | Where-Object { $_.stage -eq "gateIn" }).Count -ne 1) {
    throw "SelfTest: 定向截图计划不完整"
  }
  $targetedValid = [ordered]@{
    result = [ordered]@{
      targeted = "true"; targetedStage = "done"; targetedError = "none"; cleaned = "true"
      targetedRoster = 17; godlike = 1; maxStreak = 10; kills = 15
      godlikeGateIn = 1; godlikeCenter = 1; godlikeGateOut = 1
      targetedAceAuthorityStreak = 10; targetedAceBoardStreak = 10; targetedAceAuthorityMaxStreak = 10
      targetedAceBoardKills = 10; targetedBoardAceKills = 10
      targetedAimEnabled = 1; targetedAimSelections = 10
      targetedHarborAimBlocks = 2; targetedHarborFiresAccepted = 0; targetedHarborFireSubmits = 0
      targetedVictimStreakAtFive = 5; targetedStreakBroadcastMax = 10
      targetedBoardGodlikeBroadcasts = 1; targetedGodlikeBroadcasts = 1
      targetedStreakBroadcasts = 1; targetedKillBroadcasts = 1
      targetedShutdownBroadcasts = 1; targetedShutdownEndedStreak = 5
      targetedDualBroadcasts = 1; targetedObserverBroadcasts = 1; targetedObserverDualBroadcasts = 1
      targetedBoardHook = "true"; targetedAimHook = "true"; targetedAceRedName = "true"
      targetedAceBoardTitle = "超神"; targetedAceShipTitles = "海贼王,超神"
      targetedShutdownVictim = "victim-1"; targetedVictimPlayerId = "victim-1"
      stepN = 1; battleN = 1; stepP95 = "1.0"; stepMax = "1.0"; battleP95 = "1.0"; battleMax = "1.0"
    }
    runtime = [ordered]@{ client = [ordered]@{ run = "cli-self" } }
    client_perf = [ordered]@{
      run = "cli-self"; duration_s = "10.0"; sample_count = 100; avg_fps = "30.0"; low1_fps = "20.0"
      max_frame_ms = "40.0"; over_50ms_count = 0; render_samples = 10; render_fps_avg = "30.0"
      render_fps_min = "25.0"; lua_kib = "1000.0"; lua_start_kib = "900.0"; missing_fields = @()
    }
  }
  if ((Get-M4TargetedOutcomeGaps $targetedValid).Count -ne 0) {
    throw "SelfTest: 完整定向结果被误判失败 $((Get-M4TargetedOutcomeGaps $targetedValid) -join '; ')"
  }
  foreach ($badCase in @(
    @{ field = "godlike"; value = 0 },
    @{ field = "maxStreak"; value = 9 },
    @{ field = "godlikeCenter"; value = 0 },
    @{ field = "targetedDualBroadcasts"; value = 0 },
    @{ field = "targetedObserverDualBroadcasts"; value = 0 },
    @{ field = "targetedHarborAimBlocks"; value = 0 },
    @{ field = "targetedHarborFiresAccepted"; value = 1 },
    @{ field = "targetedBoardAceKills"; value = 9 },
    @{ field = "targetedAceBoardStreak"; value = 9 }
  )) {
    $badTargeted = $targetedValid | ConvertTo-Json -Depth 10 | ConvertFrom-Json
    $badTargeted.result.($badCase.field) = $badCase.value
    if ((Get-M4TargetedOutcomeGaps $badTargeted).Count -eq 0) {
      throw "SelfTest: 非法定向结果未被识别 $($badCase.field)=$($badCase.value)"
    }
  }
  $badTargeted = $targetedValid | ConvertTo-Json -Depth 10 | ConvertFrom-Json
  $badTargeted.result.targetedAceBoardTitle = "海贼王"
  $badTargeted.result.targetedAceShipTitles = "海贼王"
  if ((Get-M4TargetedOutcomeGaps $badTargeted).Count -lt 2) { throw "SelfTest: 缺超神称号未被识别" }
  $badTargeted = $targetedValid | ConvertTo-Json -Depth 10 | ConvertFrom-Json
  $badTargeted.result.targetedShutdownVictim = "other"
  if ((Get-M4TargetedOutcomeGaps $badTargeted).Count -eq 0) { throw "SelfTest: 双广播对象不符未被识别" }
  $badTargeted = $targetedValid | ConvertTo-Json -Depth 10 | ConvertFrom-Json
  $badTargeted.result.PSObject.Properties.Remove("targetedHarborFiresAccepted")
  if ((Get-M4TargetedOutcomeGaps $badTargeted).Count -eq 0) { throw "SelfTest: 定向缺字段未被识别" }
  $badTargeted = $targetedValid | ConvertTo-Json -Depth 10 | ConvertFrom-Json
  $badTargeted.result.targetedStage = "transit"
  if ((Get-M4TargetedOutcomeGaps $badTargeted).Count -eq 0) { throw "SelfTest: 未完成定向阶段未被识别" }
  $targetedShots = @()
  foreach ($expectedShot in (Get-M4TargetedShotPlan)) {
    $targetedShots += [ordered]@{
      key = $expectedShot.key; name = $expectedShot.name; valid = $true; reason_code = "FRAME_VALID"
      sha256 = ("A" * 64); camera_ok = $true
      camera = $goodShot.camera; camera_check = $goodShot.camera_check; camera_after = $goodShot.camera_after
    }
  }
  if ((Get-M4ShotGaps $targetedShots (Get-M4TargetedShotPlan)).Count -ne 0) {
    throw "SelfTest: 定向完整截图证据被误判失败"
  }
  if ((Get-M4ShotGaps @($targetedShots[0]) (Get-M4TargetedShotPlan)).Count -lt 6) {
    throw "SelfTest: 定向缺截图仍放行"
  }
  Write-Output "M4_SELFTEST_OK"
  return
}

$ErrorActionPreference = "Stop"
$repo = (Resolve-Path "$PSScriptRoot/../..").ProviderPath
if ((Get-Location).ProviderPath -ne $repo) { throw "请在仓库根运行" }
$storage = if ($Persistent) { "DataStore" } else { "Snapshot" }
$outLabel = if ($OutDir) { $OutDir } else { "tmp/m4-soak600-<yyyyMMdd-HHmmss>" }
$modeLabel = if ($TargetedSupplement) { "定向补充 17 名满阶本地机器人，十杀/称号/双广播/过门/港内停攻/无遮挡机位（不是 600 秒全场）" } else { "M4-C1 100 名本地机器人 + 10 候补，600 秒（60×10s）" }
Write-Host "计划 $modeLabel，独立 $storage 隔离档，编辑器实例 $EditorInstance，输出 $outLabel"
Write-Host "独立实测副场（同一候选单独开场，不与主场样本拼接，不以首轮分散集结冒充齐射）："
Write-Host ('  复用 M3 机位采集 32/100 formed/volley/impact/midFight 截图与帧耗：pwsh -NoProfile -Command "& tools/e2e/m2_pressure.ps1 -EditorInstance ' + $EditorInstance + ' -Size 32,100 -OutDir tmp/m3-86-screenshots -Apply"')
Write-Host ('  同刻齐射/命中/帧耗：pwsh -NoProfile -Command "& tools/e2e/m3_load.ps1 -Size 32,100 -Scenario volley -EditorInstance ' + $EditorInstance + ' -OutDir tmp/m3-86-volley -Apply"')
Write-Host ('  持续混战/帧耗：      pwsh -NoProfile -Command "& tools/e2e/m3_load.ps1 -Size 32,100 -Scenario autoaim -EditorInstance ' + $EditorInstance + ' -OutDir tmp/m3-86-midfight -Apply"')
Write-Host "  32/100 关键帧映射：formed=c3_formed.png、volley=c3_volley.png（同刻齐射）、impact=c3_impact.png、midFight=c3_autoImpact.png/c3_firing.png；m2_pressure 还留存 c3_cleared.png 与 full-tier 帧窗。"
Write-Host "门禁：-Apply 必须显式传 -TestGate；只在临时 stage 副本切换 TEST_GATE_MODE=test，boot_context 原样复制并核对哈希。推送与恢复前后均审阅 code diff 和 code push --dry-run --show-diff。"
if (-not $Apply) {
  Write-Host "dry-run：未部署、未起试玩、未写任何文件；加 -TestGate -Apply 执行。"
  return
}
if (-not $TestGate) {
  throw "-Apply 需要显式 -TestGate：只在隔离 stage 副本开启 TEST_GATE_MODE=test，不修改仓库 main.lua 或 boot_context.lua"
}

if (-not $OutDir) { $OutDir = "tmp/m4-soak600-" + (Get-Date -Format "yyyyMMdd-HHmmss") }
if (-not [IO.Path]::IsPathRooted($OutDir)) { $OutDir = Join-Path $repo $OutDir }
$OutDir = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
$scriptDir = $PSScriptRoot
$script:baseArgs = @("--timeout", "60")
if ($EditorInstance -ne "") { $script:baseArgs += @("--editor-instance", $EditorInstance) }
$script:report = $null
$script:summaryPath = Join-Path $OutDir "summary.json"
$script:serverRun = $null
$script:clientRun = $null
$script:editorPid = $null
$script:editorCreated = $null
$script:head = $null
$script:worktreeDirty = $null

function Invoke-CliRaw {
  param([string[]]$CliArgs, [switch]$Json, [switch]$AllowFail)
  $all = @()
  if ($Json) { $all += "--json" }
  $all += $script:baseArgs
  $all += $CliArgs
  $raw = & $CliPath @all 2>&1 | Out-String
  $code = $LASTEXITCODE
  if (-not $AllowFail -and $code -ne 0) {
    throw "editor-cli failed (exit=$code): $($CliArgs -join ' ')`n$raw"
  }
  return [pscustomobject]@{ ExitCode = $code; Raw = $raw }
}

function Invoke-CliJson {
  param([string[]]$CliArgs, [switch]$AllowFail)
  $res = Invoke-CliRaw -CliArgs $CliArgs -Json -AllowFail:$AllowFail
  $parsed = $null
  $start = $res.Raw.IndexOf("{")
  if ($start -ge 0) {
    try { $parsed = $res.Raw.Substring($start) | ConvertFrom-Json } catch { $parsed = $null }
  }
  return [pscustomobject]@{ ExitCode = $res.ExitCode; Raw = $res.Raw; Data = $parsed }
}

function Invoke-M4WorkspaceReview {
  param(
    [string]$Phase,
    [string]$Workspace,
    [string]$OutputDirectory
  )
  $diffRes = Invoke-CliJson -CliArgs @("code", "diff", "--workspace", $Workspace, "--show-diff")
  $diffSummary = Get-M4ChangelistSummary $diffRes "code diff ($Phase)"
  $diffFile = "code-diff-$Phase.txt"
  [IO.File]::WriteAllText((Join-Path $OutputDirectory $diffFile), [string]$diffRes.Raw, [Text.UTF8Encoding]::new($false))
  $dryRes = Invoke-CliJson -CliArgs @("code", "push", "--workspace", $Workspace, "--dry-run", "--show-diff")
  $dryOk = [bool](Test-M4PushDryRunReceipt $dryRes "code push --dry-run ($Phase)")
  $dryFile = "code-push-dry-run-$Phase.txt"
  [IO.File]::WriteAllText((Join-Path $OutputDirectory $dryFile), [string]$dryRes.Raw, [Text.UTF8Encoding]::new($false))
  return [ordered]@{
    phase = $Phase
    workspace_verified = $true
    code_diff = $diffSummary
    code_diff_total = $diffSummary.total
    show_diff_file = $diffFile
    push_dry_run_reviewed = $dryOk
    push_dry_run_exit = $dryRes.ExitCode
    push_dry_run_file = $dryFile
  }
}

function Get-EditorStatus {
  $deadline = [DateTime]::UtcNow.AddSeconds(180)
  do {
    $res = Invoke-CliJson -CliArgs @("status") -AllowFail
    if ($res.ExitCode -eq 0 -and $res.Data) { return $res.Data }
    if ($res.Raw -notmatch "EDITOR_MAIN_THREAD_BUSY|RPC_TIMEOUT|CONNECTION_ERROR|RPC_ERROR|main thread busy|-32011" -or
        [DateTime]::UtcNow -ge $deadline) {
      if (-not $res.Data) { throw "status did not return JSON: $($res.Raw)" }
      throw "status 失败: $($res.Raw)"
    }
    Start-Sleep -Seconds 2
  } while ($true)
}

function Start-Playtest {
  $deadline = [DateTime]::UtcNow.AddSeconds(90)
  do {
    $res = Invoke-CliJson -CliArgs @("play", "start") -AllowFail
    if ($res.ExitCode -eq 0) { return }
    if ($res.Raw -notmatch "EDITOR_MAIN_THREAD_BUSY|RPC_TIMEOUT|CONNECTION_ERROR|RPC_ERROR|main thread busy|-32011" -or
        [DateTime]::UtcNow -ge $deadline) {
      throw "play start 失败 $($res.Raw)"
    }
    Start-Sleep -Seconds 2
  } while ($true)
}

function Wait-EditorState {
  param([string]$Target, [int]$TimeoutSec = 90)
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ((Get-Date) -lt $deadline) {
    $d = Get-EditorStatus
    if ($Target -eq "playing" -and $d.in_game_runtime -eq $true -and $d.editor_state -eq "playing") { return $d }
    if ($Target -eq "idle" -and $d.edit_mode -eq $true -and $d.in_game_runtime -eq $false -and $d.editor_state -eq "idle") { return $d }
    Start-Sleep -Milliseconds 700
  }
  throw "Timed out waiting for editor state: $Target"
}

function Invoke-Probe {
  param([string]$Platform, [string]$FilePath)
  $res = Invoke-CliJson -CliArgs @("exec", "--platform", $Platform, "--file", $FilePath, "--exec-timeout", "55") -AllowFail
  if ($res.ExitCode -ne 0 -or $res.Data.success -ne $true -or
      $res.Data.execution_mode -ne "sync_eval" -or $res.Data.result_truncated) {
    $msg = if ($res.Data -and $res.Data.error) { [string]$res.Data.error.message } else { $res.Raw }
    return [pscustomobject]@{ ok = $false; text = $msg }
  }
  return [pscustomobject]@{ ok = $true; text = [string]$res.Data.result }
}

function Read-ProbeFields([string]$Text, [string]$Prefix) {
  if (-not $Text.StartsWith("$Prefix ")) { throw "未收到 $Prefix 回执，实际为 $Text" }
  $fields = @{}
  foreach ($token in ($Text -split "\s+")) {
    if ($token -match "^([a-zA-Z_][a-zA-Z0-9_]*)=(.+)$") { $fields[$Matches[1]] = $Matches[2] }
  }
  return $fields
}

function Save-JsonFile {
  param([string]$Path, $Data)
  $tempPath = "$Path.$PID.tmp"
  try {
    $json = $Data | ConvertTo-Json -Depth 18
    [IO.File]::WriteAllText($tempPath, $json, [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($tempPath, $Path, $true)
  } finally {
    if (Test-Path -LiteralPath $tempPath) { Remove-Item -LiteralPath $tempPath }
  }
}

function Save-Report {
  $script:report.updated_at = [DateTimeOffset]::Now.ToString("o")
  Save-JsonFile $script:summaryPath $script:report
}

# 满载期间编辑器主线程可能短暂忙，统一在此重试并保留原始报错。
function Invoke-DuelCode([string]$Platform, [string]$Source) {
  $deadline = [DateTime]::UtcNow.AddSeconds(100)
  do {
    try {
      $res = Invoke-CliJson @("exec", "--platform", $Platform, $Source, "--exec-timeout", "55")
      if (-not $res.Data.success -or $res.Data.execution_mode -ne "sync_eval" -or $res.Data.result_truncated) {
        throw "$Platform 执行失败 $($res.Raw)"
      }
      return ([string]$res.Data.result).Trim()
    } catch {
      if ("$_" -notmatch "EDITOR_MAIN_THREAD_BUSY|RPC_TIMEOUT|CONNECTION_ERROR|RPC_ERROR|main thread busy|-32011" -or
          [DateTime]::UtcNow -ge $deadline) { throw }
      Start-Sleep -Milliseconds 400
    }
  } while ($true)
}

function Read-DuelProbe([string]$Platform, [string]$Name) {
  $res = Invoke-Probe $Platform (Join-Path $scriptDir "$Name.lua")
  if (-not $res.ok) { throw "$Name 失败 $($res.text)" }
  return $res.text.Trim()
}

$m4ViewSource = @'
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsClient(), "仅限 Studio 客户端")
local main = require("client.main")
if main.m4SoakView then return main.m4SoakView.read() end
local world = game:GetService("World")
local profileService = game:GetService("ProfileService")
local startRun = main.runtime.banner.runId
local HISTOGRAM_SLOTS = 1001
local function heap_kib()
  if type(collectgarbage) == "function" then
    local ok, value = pcall(collectgarbage, "count")
    if ok and type(value) == "number" then return value end
  end
end
local function new_state()
  return {
    samples = 0, sumDt = 0, maxDt = 0, over50 = 0, counts = {}, sums = {},
    renderSamples = 0, renderSum = 0, renderMin = nil,
    started = world:GetServerTime(), startHeap = heap_kib(),
  }
end
local total = new_state()
local window = nil
local nextSample = 1
local function sample_render()
  local ok, scene = pcall(function() return profileService:GetSceneProfileData() end)
  local rate = ok and scene and scene.render_rate
  local function add(state)
    if type(rate) == "number" and rate > 0 then
      state.renderSamples = state.renderSamples + 1
      state.renderSum = state.renderSum + rate
      if state.renderMin == nil or rate < state.renderMin then state.renderMin = rate end
    end
  end
  add(total)
  if window then add(window) end
end
local function sample_frame(state, deltaTime)
  state.samples = state.samples + 1
  state.sumDt = state.sumDt + deltaTime
  if deltaTime > state.maxDt then state.maxDt = deltaTime end
  if deltaTime > 0.05 then state.over50 = state.over50 + 1 end
  local slot = math.min(HISTOGRAM_SLOTS, math.floor(deltaTime * 1000) + 1)
  state.counts[slot] = (state.counts[slot] or 0) + 1
  state.sums[slot] = (state.sums[slot] or 0) + deltaTime
end
local function low1_fps(state)
  if state.samples == 0 then return nil end
  local want = math.max(1, math.floor(state.samples * 0.01))
  local remaining, totalDt = want, 0
  for i = HISTOGRAM_SLOTS, 1, -1 do
    local count = state.counts[i] or 0
    if count > 0 then
      if remaining >= count then
        totalDt = totalDt + state.sums[i]
        remaining = remaining - count
      else
        totalDt = totalDt + state.sums[i] * (remaining / count)
        remaining = 0
      end
      if remaining == 0 then break end
    end
  end
  if totalDt > 0 then return want / totalDt end
end
sample_render()
local connection = run.Heartbeat:Connect(function(deltaTime)
  if not (deltaTime > 0 and deltaTime < math.huge) then return end
  sample_frame(total, deltaTime)
  if window then sample_frame(window, deltaTime) end
  if total.sumDt >= nextSample then
    nextSample = total.sumDt + 1
    sample_render()
  end
end)
local probe = {}
local final
local function report(state, label)
  assert(main.runtime.banner.runId == startRun, "运行号已切换")
  local fields = { "M4_VIEW", "run=" .. startRun, "label=" .. label, "clock=Heartbeat" }
  local function add(key, value)
    fields[#fields + 1] = key .. "=" .. (value and string.format("%.6f", value) or "none")
  end
  add("duration_s", world:GetServerTime() - state.started)
  add("sample_count", state.samples)
  add("avg_fps", state.samples > 0 and state.samples / state.sumDt or nil)
  add("low1_fps", low1_fps(state))
  add("max_frame_ms", state.samples > 0 and state.maxDt * 1000 or nil)
  add("over_50ms_count", state.over50)
  add("render_samples", state.renderSamples)
  add("render_fps_avg", state.renderSamples > 0 and state.renderSum / state.renderSamples or nil)
  add("render_fps_min", state.renderMin)
  add("lua_kib", heap_kib())
  add("lua_start_kib", state.startHeap)
  return table.concat(fields, " ")
end
function probe.read() return report(window or total, window and "window" or "total") end
function probe.split()
  local line = report(window or total, window and "window" or "total")
  window = new_state()
  return line
end
local cameraSaved = nil
local cameraTarget = nil
local CAMERA_POSITION_TOLERANCE = 0.05
local CAMERA_LOOK_DOT_MIN = 0.999
local function camera_token(value)
  return (tostring(value or "unknown"):gsub("%s+", "_"))
end
local function finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end
local function camera_mode_none()
  return (Enums and Enums.CameraMode and Enums.CameraMode.NONE) or 0
end
local function get_camera()
  local svc = game:GetService("CameraService")
  assert(svc, "no_camera_service")
  local cam = svc.LiveCamera or svc.MainCamera
  assert(cam, "no_camera")
  return svc, cam
end
local function save_camera(cam)
  if cameraSaved ~= nil then return end
  local saved = {}
  local ok, value = pcall(function() return cam.Mode end)
  if ok then saved.mode = value end
  ok, value = pcall(function() return cam.CameraType end)
  if ok then saved.cameraType = value end
  ok, value = pcall(function() return cam.CFrame end)
  if ok then saved.cFrame = value end
  ok, value = pcall(function() return cam.TrackingUnit end)
  if ok then saved.trackingUnit = value end
  ok, value = pcall(function() return cam.UserRotateEnabled end)
  if ok then saved.userRotateEnabled = value end
  cameraSaved = saved
end
local function verify_camera(cam, target, action)
  local cframe = cam.CFrame
  assert(cframe and cframe.Position and cframe.LookVector, "no_camera_cframe")
  local pos, look = cframe.Position, cframe.LookVector
  local dx, dy, dz = pos.x - target.x, pos.y - target.y, pos.z - target.z
  local posErr = math.sqrt(dx * dx + dy * dy + dz * dz)
  local lx, ly, lz = target.tx - target.x, target.ty - target.y, target.tz - target.z
  local len = math.sqrt(lx * lx + ly * ly + lz * lz)
  assert(len > 1e-6, "degenerate_camera_target")
  lx, ly, lz = lx / len, ly / len, lz / len
  local dot = look.x * lx + look.y * ly + look.z * lz
  local none = camera_mode_none()
  local modeOk = cam.Mode == none
  if not modeOk and tonumber(cam.Mode) ~= nil and tonumber(none) ~= nil then
    modeOk = tonumber(cam.Mode) == tonumber(none)
  end
  local trackingNone = cam.TrackingUnit == nil
  local cameraTypeOk, userRotateOk = true, true
  if Enums and Enums.CameraType and Enums.CameraType.Fixed ~= nil then
    cameraTypeOk = cam.CameraType == Enums.CameraType.Fixed
    if not cameraTypeOk and tonumber(cam.CameraType) ~= nil then
      cameraTypeOk = tonumber(cam.CameraType) == tonumber(Enums.CameraType.Fixed)
    end
  end
  if cam.UserRotateEnabled ~= nil then userRotateOk = cam.UserRotateEnabled == false end
  local posOk = posErr <= CAMERA_POSITION_TOLERANCE
  local lookOk = dot >= CAMERA_LOOK_DOT_MIN
  local ok = modeOk and trackingNone and cameraTypeOk and userRotateOk and posOk and lookOk
  local reason = nil
  if not modeOk then reason = "mode_not_fixed"
  elseif not trackingNone then reason = "tracking_not_cleared"
  elseif not cameraTypeOk then reason = "camera_type_not_fixed"
  elseif not userRotateOk then reason = "user_rotate_not_disabled"
  elseif not posOk then reason = "position_mismatch"
  elseif not lookOk then reason = "look_mismatch" end
  local line = string.format(
    "M4_CAM ok=%d action=%s mode_ok=%d tracking_none=%d camera_type_ok=%d user_rotate_ok=%d pos_err=%.4f look_dot=%.6f px=%.4f py=%.4f pz=%.4f tx=%.4f ty=%.4f tz=%.4f",
    ok and 1 or 0, action, modeOk and 1 or 0, trackingNone and 1 or 0,
    cameraTypeOk and 1 or 0, userRotateOk and 1 or 0,
    posErr, dot, pos.x, pos.y, pos.z, target.tx, target.ty, target.tz)
  if reason then line = line .. " reason=" .. camera_token(reason) end
  return line
end
function probe.camera(x, y, z, tx, ty, tz)
  for _, value in ipairs({ x, y, z, tx, ty, tz }) do
    if not finite_number(value) then return "M4_CAM ok=0 action=set reason=invalid_coord" end
  end
  local target = { x = x, y = y, z = z, tx = tx, ty = ty, tz = tz }
  local ok, result = pcall(function()
    local svc, cam = get_camera()
    save_camera(cam)
    cameraTarget = target
    local errors = {}
    local function attempt(name, fn)
      local passed, err = pcall(fn)
      if not passed then errors[#errors + 1] = name .. ":" .. camera_token(err) end
    end
    attempt("user_rotate", function() cam.UserRotateEnabled = false end)
    attempt("tracking", function() cam.TrackingUnit = nil end)
    attempt("camera_type", function()
      if Enums and Enums.CameraType and Enums.CameraType.Fixed ~= nil then
        cam.CameraType = Enums.CameraType.Fixed
      end
    end)
    attempt("mode", function() cam.Mode = camera_mode_none() end)
    cam.CFrame = CFrame.LookAt(Vector3.New(x, y, z), Vector3.New(tx, ty, tz), Vector3.New(0, 1, 0))
    assert(svc.ManualRefresh, "no_manual_refresh")
    svc:ManualRefresh()
    local verified = verify_camera(cam, target, "set")
    if #errors > 0 then verified = verified .. " assign_errors=" .. table.concat(errors, ",") end
    return verified
  end)
  if not ok then
    cameraTarget = nil
    return "M4_CAM ok=0 action=set reason=" .. camera_token(result)
  end
  return result
end
function probe.camera_check()
  local ok, result = pcall(function()
    local _, cam = get_camera()
    assert(cameraTarget, "no_camera_target")
    return verify_camera(cam, cameraTarget, "check")
  end)
  if not ok then return "M4_CAM ok=0 action=check reason=" .. camera_token(result) end
  return result
end
function probe.camera_restore()
  if cameraSaved == nil then
    cameraTarget = nil
    return "M4_CAM ok=1 action=restore saved=0 mode_ok=1 tracking_ok=1"
  end
  local saved = cameraSaved
  local ok, result = pcall(function()
    local svc, cam = get_camera()
    local errors = {}
    local function attempt(name, fn)
      local passed, err = pcall(fn)
      if not passed then errors[#errors + 1] = name .. ":" .. camera_token(err) end
    end
    if saved.mode ~= nil then attempt("mode", function() cam.Mode = saved.mode end) end
    if saved.cameraType ~= nil then attempt("camera_type", function() cam.CameraType = saved.cameraType end) end
    attempt("tracking", function() cam.TrackingUnit = saved.trackingUnit end)
    if saved.cFrame ~= nil then attempt("cframe", function() cam.CFrame = saved.cFrame end) end
    if saved.userRotateEnabled ~= nil then
      attempt("user_rotate", function() cam.UserRotateEnabled = saved.userRotateEnabled end)
    end
    assert(svc.ManualRefresh, "no_manual_refresh")
    svc:ManualRefresh()
    local modeOk = saved.mode == nil or cam.Mode == saved.mode
    local trackingOk = cam.TrackingUnit == saved.trackingUnit
    local cameraTypeOk = saved.cameraType == nil or cam.CameraType == saved.cameraType
    local userRotateOk = saved.userRotateEnabled == nil or cam.UserRotateEnabled == saved.userRotateEnabled
    local cframeOk, cframePosErr, cframeLookDot = true, 0, 1
    if saved.cFrame ~= nil then
      local current = cam.CFrame
      local currentPos = current and current.Position
      local currentLook = current and current.LookVector
      local savedPos = saved.cFrame.Position
      local savedLook = saved.cFrame.LookVector
      if not (currentPos and currentLook and savedPos and savedLook) then
        cframeOk = false
      else
        local dx, dy, dz = currentPos.x - savedPos.x, currentPos.y - savedPos.y, currentPos.z - savedPos.z
        cframePosErr = math.sqrt(dx * dx + dy * dy + dz * dz)
        cframeLookDot = currentLook.x * savedLook.x + currentLook.y * savedLook.y + currentLook.z * savedLook.z
        cframeOk = cframePosErr <= CAMERA_POSITION_TOLERANCE and cframeLookDot >= CAMERA_LOOK_DOT_MIN
      end
    end
    local cframeRequired = saved.cFrame ~= nil and saved.trackingUnit == nil
    local restored = modeOk and trackingOk and cameraTypeOk and userRotateOk and ((not cframeRequired) or cframeOk)
    local line = string.format(
      "M4_CAM ok=%d action=restore saved=1 mode_ok=%d tracking_ok=%d camera_type_ok=%d cframe_ok=%d user_rotate_ok=%d cframe_required=%d cframe_pos_err=%.4f cframe_look_dot=%.6f",
      restored and 1 or 0, modeOk and 1 or 0, trackingOk and 1 or 0, cameraTypeOk and 1 or 0,
      cframeOk and 1 or 0, userRotateOk and 1 or 0, cframeRequired and 1 or 0, cframePosErr, cframeLookDot)
    if #errors > 0 then line = line .. " assign_errors=" .. table.concat(errors, ",") end
    if not restored then line = line .. " reason=restore_mismatch" end
    return line
  end)
  cameraTarget = nil
  if not ok then return "M4_CAM ok=0 action=restore saved=1 reason=" .. camera_token(result) end
  if result:match("^M4_CAM ok=1 ") then cameraSaved = nil end
  return result
end
function probe.stop()
  if not final then
    if cameraSaved ~= nil then pcall(probe.camera_restore) end
    if connection then connection:Disconnect() connection = nil end
    final = report(total, "total")
    main.m4SoakView = nil
  end
  return final
end
main.m4SoakView = probe
return probe.read()
'@

. "$PSScriptRoot/playtest_workspace.ps1"
. "$PSScriptRoot/m1_stage.ps1"

function Confirm-M4Runtime {
  $script:report.runtime = [ordered]@{}
  foreach ($side in "server", "client") {
    $source = @"
local m = require('$side.main')
local b = m.runtime.banner
local scope = m.profileBridge and m.profileBridge.isolation.testScope or '-'
return string.format("M4_RUN side=%s build=%s protocol=%s run=%s scope=%s", b.side, b.buildTag,
  b.protocolVersion, b.runId, scope)
"@
    $banner = Read-ProbeFields (Invoke-DuelCode $side $source) "M4_RUN"
    if ($banner.side -cne $side -or -not $banner.run -or -not $banner.build -or -not $banner.protocol) {
      throw "$side 缺运行编号、构建或协议"
    }
    $script:report.runtime[$side] = $banner
  }
  $server = $script:report.runtime.server
  $client = $script:report.runtime.client
  if ($server.scope -cne $script:report.scope -or $server.build -cne $client.build -or
      $server.protocol -ne $client.protocol) {
    throw "隔离域应为 $($script:report.scope)，双端实测 $($script:report.runtime | ConvertTo-Json -Compress)"
  }
  $script:serverRun = $server.run
  $script:clientRun = $client.run
}

function Confirm-FirstSkill {
  $probe = @"
if not game:GetService('RunService'):IsStudio() then return 'unavailable' end
local m = require('client.main')
local snapshot = m.runtime.syncState.currentSnapshot
local growth = snapshot and snapshot.combat.growth
if not growth or snapshot.combat.death then return 'waiting' end
if #growth.skills > 0 and snapshot.controllable then return 'ready ' .. growth.skills[1] end
for _, choice in ipairs(m.skillPanel:get_interactables().list) do
  if choice.index and choice.skillId == 10 and choice.available and choice.center then
    return string.format('choose %.0f %.0f', choice.center.x, choice.center.y)
  end
end
return 'waiting'
"@
  $deadline = [DateTime]::UtcNow.AddSeconds(30)
  $sent = $false
  do {
    $res = Invoke-CliJson @("exec", "--platform", "client", $probe)
    if (-not $res.Data.success -or $res.Data.execution_mode -ne "sync_eval") { throw $res.Raw }
    $state = ([string]$res.Data.result).Trim()
    if ($state -match '^ready (\d+)$') {
      if ($sent -and [int]$Matches[1] -ne 10) { throw "首选回执不符，实测技能为 $($Matches[1])" }
      $script:report.first_skill = @{ selected = [int]$Matches[1]; tapped = $sent }
      return
    }
    if (-not $sent -and $state -match '^choose (\d+) (\d+)$') {
      $tap = Invoke-CliJson @("input", "touch", $Matches[1], $Matches[2], "--phase", "tap")
      if (-not $tap.Data.success) { throw $tap.Raw }
      $sent = $true
    }
    Start-Sleep -Milliseconds 300
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "等待首选回执或恢复驾驶超时，最后状态为 $state"
}

function Wait-M4PlayerReady {
  $source = @'
local m = require('server.main')
local registry = require('server.rules.session_registry')
local geometry = require('server.rules.combat_geometry')
local scene = require('common.domain.sea_map').get_scene()
local count, inHarbor, outside = 0, 0, 0
for _, s in ipairs(registry.list_active_sessions(m.runtime.registry)) do
  if s.shipPosition and s.combat then
    count = count + 1
    if geometry.in_harbor(scene, s.shipPosition) then inHarbor = inHarbor + 1 else outside = outside + 1 end
  end
end
return string.format("M4_READY count=%d inHarbor=%d outside=%d", count, inHarbor, outside)
'@
  $deadline = [DateTime]::UtcNow.AddSeconds(45)
  do {
    $line = Invoke-DuelCode server $source
    $fields = Read-ProbeFields $line "M4_READY"
    if ([int]$fields.count -ge 1 -and [int]$fields.inHarbor -ge 1) { return $fields }
    Start-Sleep -Milliseconds 500
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "PC 观察端未在港内就绪，最后回执 $line"
}

function Ensure-M4ObserverAlive {
  $source = @'
local m = require('client.main')
local snapshot = m.runtime.syncState.currentSnapshot
local death = snapshot and snapshot.combat and snapshot.combat.death
if not death then return 'M4_OBS alive' end
local panel = m.revivalPanel
if panel and type(panel.use) == 'function' then panel:use('revive_safe') end
return 'M4_OBS dead'
'@
  $deadline = [DateTime]::UtcNow.AddSeconds(30)
  do {
    $line = Invoke-DuelCode client $source
    if ($line -match '^M4_OBS alive') {
      Start-Sleep -Milliseconds 600
      return
    }
    Start-Sleep -Milliseconds 400
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "PC 观察端未恢复存活，无法采集无遮挡截图：$line"
}

function Read-M4Probe([string]$Command = "read()") {
  $line = Invoke-DuelCode server "return require('server.main').m4Soak600Probe.$Command"
  $fields = Read-ProbeFields $line "M4_SOAK"
  if ($fields.run -cne $script:serverRun) { throw "服务端运行号不匹配 $line" }
  if ($fields.phase -ne "idle" -and $fields.error -ne "none") { throw "探针失败 $line" }
  return $fields
}

function Read-M4Segment([int]$Index) {
  $line = Invoke-DuelCode server "return require('server.main').m4Soak600Probe.segment($Index)"
  $fields = Read-ProbeFields $line "M4_SEG"
  if ($fields.run -cne $script:serverRun) { throw "分段运行号不匹配 $line" }
  return $fields
}

function Read-M4Detail {
  $rows = @()
  $pages = 1
  for ($page = 1; $page -le $pages; $page++) {
    $line = Invoke-DuelCode server "return require('server.main').m4Soak600Probe.detail($page)"
    $fields = Read-ProbeFields $line "M4_DETAIL"
    if ($fields.run -cne $script:serverRun) { throw "明细运行号不匹配 $line" }
    if ($fields.error) { throw "明细分页失败 $line" }
    $pages = [int]$fields.pages
    foreach ($row in ($fields.rows -split "\|")) {
      $parts = $row -split ":"
      if ($parts.Count -ne 2) { continue }
      $numbers = $parts[1] -split "/"
      $rows += [ordered]@{
        index = [int]$parts[0]
        acceptedFires = [int]$numbers[0]
        shipHits = [int]$numbers[1]
        kills = [int]$numbers[2]
        deaths = [int]$numbers[3]
        respawns = [int]$numbers[4]
        repairs = [int]$numbers[5]
        operated = ($numbers[6] -eq "true")
      }
    }
  }
  return $rows
}

function Read-M4View([string]$Method = "read()") {
  $line = Invoke-DuelCode client "return require('client.main').m4SoakView.$Method"
  if ($Method -like "camera*") { return $line }
  $view = Read-ProbeFields $line "M4_VIEW"
  if ($view.run -cne $script:clientRun) { throw "客户端性能运行号不匹配 $line" }
  return $view
}

function Get-M4EditorProcess {
  $list = (Invoke-CliJson @("editor-instances", "list")).Data
  $candidates = @($list.instances | Where-Object {
    $_.map_id -ceq $script:report.map_id -and $_.status -eq "alive" -and $_.pid -gt 0
  })
  if ($candidates.Count -gt 1) {
    $candidates = @($candidates | Where-Object { $EditorInstance -in [string]$_.pid, [string]$_.http_port })
  }
  if ($candidates.Count -ne 1) { throw ("无法唯一定位本图编辑器进程 count=" + $candidates.Count + " instances=" + ($list.instances | ConvertTo-Json -Depth 4 -Compress)) }
  $proc = Get-Process -Id $candidates[0].pid -ErrorAction Stop
  return $proc
}

function Read-M4PrivateMemory {
  $proc = Get-Process -Id $script:editorPid -ErrorAction Stop
  if ($proc.StartTime -ne $script:editorCreated) { throw "编辑器进程已切换" }
  return [int64]$proc.PrivateMemorySize64
}

function Capture-M4Shot {
  param(
    [string]$Key,
    [string]$Name,
    [string]$Category,
    [hashtable]$Meta = @{},
    $CameraProof = $null,
    $CameraBefore = $null
  )
  $fileName = "$Name.png"
  $dest = Join-Path $OutDir $fileName
  $status = $null
  $v = $null
  $attempt = 0
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    $res = Invoke-CliJson -CliArgs @("screenshot", "game", "--output", $dest) -AllowFail
    $v = $null
    if ($res.Data -and $res.Data.validation) { $v = $res.Data.validation }
    if ($v -and $v.valid -eq $true -and $v.reason_code -eq "FRAME_VALID") {
      $status = "valid"
      break
    }
    Start-Sleep -Milliseconds 400
  }
  $frameValid = ($status -eq "valid")
  $cameraAfter = $null
  if ($CameraProof -and $CameraProof.ok -and $CameraBefore -and $CameraBefore.ok) {
    $cameraAfter = Test-M4CameraState
  }
  $cameraOk = [bool]($CameraProof -and $CameraProof.ok -and $CameraBefore -and $CameraBefore.ok -and
    $cameraAfter -and $cameraAfter.ok)
  $hash = if ($frameValid -and (Test-Path -LiteralPath $dest)) {
    (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
  } else { $null }
  $cameraFields = $null
  if ($CameraProof) { $cameraFields = $CameraProof.proof.fields }
  $checkFields = $null
  if ($CameraBefore) { $checkFields = $CameraBefore.proof.fields }
  $afterFields = $null
  if ($cameraAfter) { $afterFields = $cameraAfter.proof.fields }
  $shot = [ordered]@{
    key = $Key; name = $Name; file = $fileName; category = $Category; valid = $frameValid
    evidence_valid = [bool]($frameValid -and $cameraOk)
    reason_code = if ($frameValid) { [string]$v.reason_code } elseif ($v) { [string]$v.reason_code } else { "VALIDATION_FAILED" }
    attempts = if ($frameValid) { $attempt } else { 3 }; sha256 = $hash
    captured_at = [DateTimeOffset]::Now.ToString("o")
    server_run = $script:serverRun; client_run = $script:clientRun
    server_segment = $Meta.server_segment; elapsed = $Meta.elapsed
    camera = if ($CameraProof) { [string]$CameraProof.line } else { "M4_CAM ok=0 action=set reason=missing_camera" }
    camera_ok = $cameraOk
    camera_check = if ($CameraBefore) { [string]$CameraBefore.line } else { $null }
    camera_after = if ($cameraAfter) { [string]$cameraAfter.line } else { $null }
    camera_attempts = if ($CameraProof) { $CameraProof.attempts } else { 0 }
    camera_fields = $cameraFields
    camera_check_fields = $checkFields
    camera_after_fields = $afterFields
  }
  $script:report.screenshots += $shot
  Save-Report
  if (-not $frameValid) { Write-Warning "[M4] 截图帧无效 $Name $($shot.reason_code)" }
  elseif (-not $cameraOk) { Write-Warning "[M4] 截图相机证据无效 $Name" }
  return $shot
}

function Try-M4Camera {
  param([double]$X, [double]$Y, [double]$Z, [double]$TX, [double]$TY, [double]$TZ)
  $coordArgs = @(
    (ConvertTo-M4Literal $X), (ConvertTo-M4Literal $Y), (ConvertTo-M4Literal $Z),
    (ConvertTo-M4Literal $TX), (ConvertTo-M4Literal $TY), (ConvertTo-M4Literal $TZ)
  ) -join ","
  try {
    $line = Read-M4View "camera($coordArgs)"
    return $line
  } catch {
    return "M4_CAM ok=0 action=set reason=" + (("$_") -replace "\s+", "_")
  }
}

function Set-M4Camera {
  param([double]$X, [double]$Y, [double]$Z, [double]$TX, [double]$TY, [double]$TZ)
  $last = $null
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    $line = Try-M4Camera $X $Y $Z $TX $TY $TZ
    $proof = ConvertTo-M4CameraReply $line "set"
    $last = [ordered]@{ ok = $proof.ok; line = $line; proof = $proof; attempts = $attempt }
    if ($proof.ok) { return $last }
    if ($attempt -lt 3) { Start-Sleep -Milliseconds 150 }
  }
  return $last
}

function Test-M4CameraState {
  try {
    $line = Read-M4View "camera_check()"
    $proof = ConvertTo-M4CameraReply $line "check"
    return [ordered]@{ ok = $proof.ok; line = $line; proof = $proof }
  } catch {
    $line = "M4_CAM ok=0 action=check reason=" + (("$_") -replace "\s+", "_")
    $proof = ConvertTo-M4CameraReply $line "check"
    return [ordered]@{ ok = $false; line = $line; proof = $proof }
  }
}

function Restore-M4Camera {
  if (-not $script:clientProbeLoaded) {
    $line = "M4_CAM ok=1 action=restore saved=0 mode_ok=1 tracking_ok=1"
    return [ordered]@{ ok = $true; line = $line; proof = (ConvertTo-M4CameraReply $line "restore") }
  }
  try {
    $line = Read-M4View "camera_restore()"
    $proof = ConvertTo-M4CameraReply $line "restore"
    return [ordered]@{ ok = $proof.ok; line = $line; proof = $proof }
  } catch {
    $line = "M4_CAM ok=0 action=restore reason=" + (("$_") -replace "\s+", "_")
    return [ordered]@{ ok = $false; line = $line; proof = (ConvertTo-M4CameraReply $line "restore") }
  }
}

function Get-M4Anchors {
  $source = @'
local ok, value = pcall(function()
  local map = require('common.domain.sea_map').get_scene()
  local function finite(number)
    return type(number) == "number" and number == number and number ~= math.huge and number ~= -math.huge
  end
  local harbor = map.harbors[1]
  local gate = harbor and harbor.gates and harbor.gates[1]
  local gx, gz = 0, 0
  local gateOk = false
  if gate and gate.a and gate.b and finite(gate.a.x) and finite(gate.a.z)
      and finite(gate.b.x) and finite(gate.b.z) then
    gx, gz = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
    gateOk = true
  end
  local chest = map.chests and map.chests[1]
  local cx, cz = 0, 0
  local chestOk = false
  if chest and finite(chest.x) and finite(chest.z) then
    cx, cz = chest.x, chest.z
    chestOk = true
  elseif chest and chest.position and finite(chest.position.x) and finite(chest.position.z) then
    cx, cz = chest.position.x, chest.position.z
    chestOk = true
  end
  local seaOk = type(map.sea) == "table" and finite(map.sea.y)
  local seaY = seaOk and map.sea.y or 0
  return string.format(
    "M4_ANCHOR gateX=%.1f gateZ=%.1f chestX=%.1f chestZ=%.1f seaY=%.1f gateOk=%d chestOk=%d seaOk=%d",
    gx, gz, cx, cz, seaY, gateOk and 1 or 0, chestOk and 1 or 0, seaOk and 1 or 0)
end)
if not ok then return "M4_ANCHOR error=1" end
return value
'@
  $anchor = [ordered]@{
    gateX = "0"; gateZ = "0"; chestX = "0"; chestZ = "0"; seaY = "0"
    gateOk = "0"; chestOk = "0"; seaOk = "0"
  }
  $script:anchorsOk = $false
  try {
    $line = Invoke-DuelCode server $source
    if ($line -match '\berror=1\b') { return $anchor }
    $parsed = Read-ProbeFields $line "M4_ANCHOR"
    foreach ($key in @("gateX", "gateZ", "chestX", "chestZ", "seaY", "gateOk", "chestOk", "seaOk")) {
      if ($parsed.ContainsKey($key)) { $anchor[$key] = [string]$parsed[$key] }
    }
    $script:anchorsOk = Test-M4AnchorFields $anchor
  } catch { }
  return $anchor
}

function Save-M4Segment {
  param([int]$Index, [switch]$FinalFlush, [switch]$NoClientSplit)
  $seg = Read-M4Segment $Index
  $client = $null
  if (-not $NoClientSplit) {
    $client = Read-M4View "split()"
  }
  $memory = Read-M4PrivateMemory
  $obj = [ordered]@{
    index = $Index
    start = (ConvertTo-M4Number $seg.start)
    end = (ConvertTo-M4Number $seg.end)
    acceptedFires = [int]$seg.acceptedFires
    rejectedFires = [int]$seg.rejectedFires
    shipToShipHits = [int]$seg.shipHits
    nonShipHits = [int]$seg.nonShipHits
    cannon = [int]$seg.cannon
    torpedo = [int]$seg.torpedo
    hits = [int]$seg.hits
    respawns = [int]$seg.respawns
    redepartures = [int]$seg.redepartures
    repairs = [int]$seg.repairs
    igniteHits = [int]$seg.igniteHits
    igniteTicks = [int]$seg.igniteTicks
    chests = [int]$seg.chests
    bottles = [int]$seg.bottles
    kills = [int]$seg.kills
    godlike = [int]$seg.godlike
    chestContest = [int]$seg.chestContest
    treeBlocks = [int]$seg.treeBlocks
    gateBlocks = [int]$seg.gateBlocks
    reviveAccepted = [int]$seg.reviveAccepted
    reviveRespawned = [int]$seg.reviveRespawned
    reviveRedeparted = [int]$seg.reviveRedeparted
    godlikeGateIn = [int]$seg.godlikeGateIn
    godlikeGateOut = [int]$seg.godlikeGateOut
    godlikeCenter = [int]$seg.godlikeCenter
    missing_fields = @($script:M4SegmentRequiredFields | Where-Object { -not $seg.ContainsKey($_) })
    gateEntries = [int]$seg.gateIn
    gateExits = [int]$seg.gateOut
    purchaseRequests = [int]$seg.purchaseReq
    selectRequests = [int]$seg.selectReq
    server = [ordered]@{
      step_samples = [int]$seg.stepN
      step_p95_ms = (ConvertTo-M4Number $seg.stepP95)
      step_max_ms = (ConvertTo-M4Number $seg.stepMax)
      battle_samples = [int]$seg.battleN
      battle_p95_ms = (ConvertTo-M4Number $seg.battleP95)
      battle_max_ms = (ConvertTo-M4Number $seg.battleMax)
    }
    editor = [ordered]@{ pid = $script:editorPid; private_memory_bytes = $memory }
    client = $null
  }
  if ($client) {
    $obj.client = [ordered]@{
      duration_s = (ConvertTo-M4Number $client.duration_s)
      sample_count = [int]$client.sample_count
      avg_fps = (ConvertTo-M4Number $client.avg_fps)
      low1_fps = (ConvertTo-M4Number $client.low1_fps)
      max_frame_ms = (ConvertTo-M4Number $client.max_frame_ms)
      over_50ms_count = [int]$client.over_50ms_count
      render_samples = [int]$client.render_samples
      render_fps_avg = (ConvertTo-M4Number $client.render_fps_avg)
      render_fps_min = (ConvertTo-M4Number $client.render_fps_min)
      lua_kib = (ConvertTo-M4Number $client.lua_kib)
      lua_start_kib = (ConvertTo-M4Number $client.lua_start_kib)
      missing_fields = @($script:M4ViewRequiredFields | Where-Object {
        -not $client.ContainsKey($_) -or [string]$client[$_] -eq "none" -or [string]$client[$_] -eq ""
      })
    }
  }
  $dir = Join-Path $OutDir "segments"
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  Save-JsonFile (Join-Path $dir ("{0:D2}.json" -f $Index)) $obj
  $script:report.segments += $obj
  Save-Report
  return $obj
}

function Resolve-M4SessionLog([string]$LogPath, [string]$Session) {
  if (-not (Test-Path -LiteralPath "$LogPath.old")) { return $LogPath }
  $stamp = '(?m)^\[\d\d:\d\d:\d\d\.\d{3}\] '
  $id = [regex]::Escape($Session) + '\r?$'
  $start = $stamp + '\[info/editor\] playtest start, id=' + $id
  $current = Get-Content -LiteralPath $LogPath -Raw -Encoding utf8
  if ($current -cmatch $start) { return $LogPath }
  $previous = Get-Content -LiteralPath "$LogPath.old" -Raw -Encoding utf8
  $match = [regex]::Match($previous, $start)
  if (-not $match.Success) { return $LogPath }
  $text = $previous.Substring($match.Index) + $current
  $stop = [regex]::Match($text, $stamp + '\[info/client\] playtest stop, id=' + $id)
  if ($stop.Success) { $text = $text.Substring(0, $stop.Index + $stop.Length) }
  if (-not $text.EndsWith("`n")) { $text = $text.TrimEnd() + "`r`n" }
  if ([regex]::Matches($text, $stamp + '\[info/editor\] playtest start, id=').Count -ne 1) {
    return $LogPath
  }
  $combined = Join-Path $OutDir "play-session-rotated.log"
  [IO.File]::WriteAllText($combined, $text, [Text.UTF8Encoding]::new($false))
  return $combined
}

function Save-M4PlayLog([string]$LogPath) {
  $session = $script:report.play_session
  $log = (Invoke-CliJson @("log", "latest", "--play-session", $session, "--log-path", $LogPath,
    "--max-bytes", "16777216")).Data
  if (-not $log) { throw "log latest 未返回结果" }
  $text = [string]$log.rawText
  [IO.File]::WriteAllText((Join-Path $OutDir "play.log"), $text, [Text.UTF8Encoding]::new($false))
  $lines = $text -split "\r?\n"
  $errors = @($lines | Where-Object { $_ -match "\[error/" })
  $warnings = @($lines | Where-Object { $_ -match "\[warning/" })
  $script:report.logs = [ordered]@{
    play_session = $session
    freshness = [string]$log.freshness.status
    truncated = [bool]$log.truncated
    error_count = $log.errorCount
    warning_count = $log.warningCount
    client_error_count = @($errors | Where-Object { $_ -match "\[error/client\]" }).Count
    server_error_count = @($errors | Where-Object { $_ -match "\[error/server\]" }).Count
    client_warning_count = @($warnings | Where-Object { $_ -match "\[warning/client\]" }).Count
    server_warning_count = @($warnings | Where-Object { $_ -match "\[warning/server\]" }).Count
    error_samples = @($errors | Select-Object -First 8)
    warning_samples = @($warnings | Select-Object -First 8)
    complete = $false
  }
  if ($log.freshness.status -cne "FRESH_COMPLETE" -or $log.playSession -cne $session -or $log.truncated) {
    throw "会话 $session 的双端日志不完整 freshness=$($log.freshness.status) truncated=$($log.truncated)"
  }
  foreach ($side in "server", "client") {
    $banner = $script:report.runtime[$side]
    $tag = "build=$($banner.build) proto=$($banner.protocol) side=$side "
    $matched = @($lines | Where-Object { $_.Contains($tag) })
    if ($matched.Count -ne 1 -or -not $matched[0].Contains("run=$($banner.run)")) {
      throw "$side 启动日志与游戏运行编号不一致 $matched"
    }
  }
  $script:report.logs.complete = $true
}

$script:head = $null
$script:worktreeDirty = $null
try {
  $script:head = (& git -C $repo rev-parse --verify HEAD 2>$null)
  $changes = & git -C $repo status --porcelain 2>$null
  $script:worktreeDirty = [bool]$changes
} catch {
  $script:head = $null
}
$stInit = Get-EditorStatus
$script:mapId = [string]$stInit.map_id
$script:mapName = [string]$stInit.map_name
$editorVersion = if ($stInit.cli_build) { [string]$stInit.cli_build.version } else { "unknown" }
$script:report = [ordered]@{
  issue = 86
  git_head = $script:head
  worktree_dirty = $script:worktreeDirty
  machine = [ordered]@{
    host = [Environment]::MachineName
    os = [Environment]::OSVersion.VersionString
    processors = [Environment]::ProcessorCount
    memory_bytes = $null
    studio = "SE Studio PC"
  }
  editor = [ordered]@{ instance = $EditorInstance; pid = $null; version = $editorVersion }
  map_id = $script:mapId
  map_name = $script:mapName
  scope = $null
  token = $null
  folder = $OutDir
  started_at = [DateTimeOffset]::Now.ToString("o")
  requested = [ordered]@{
    targeted_supplement = [bool]$TargetedSupplement
    bots = if ($TargetedSupplement) { 17 } else { 100 }
    reserves = if ($TargetedSupplement) { 0 } else { 10 }
    window_seconds = if ($TargetedSupplement) { 180 } else { 600 }
    segments = if ($TargetedSupplement) { 0 } else { 60 }
    persistent = [bool]$Persistent
  }
  all_passed_scope = if ($TargetedSupplement) { "targeted_godlike_supplement_only_not_600s_main_soak" } else { "main_soak_only_pending_independent_volley_screenshots" }
  supplement = [ordered]@{
    status = "pending_external_real_run"
    candidate_git_head = $script:head
    candidate_worktree_dirty = $script:worktreeDirty
    screenshot_command = "pwsh -NoProfile -Command `"& tools/e2e/m2_pressure.ps1 -EditorInstance $EditorInstance -Size 32,100 -OutDir '$OutDir/m3-86-screenshots' -Apply`""
    volley_command = "pwsh -NoProfile -Command `"& tools/e2e/m3_load.ps1 -Size 32,100 -Scenario volley -EditorInstance $EditorInstance -OutDir '$OutDir/m3-86-volley' -Apply`""
    midfight_command = "pwsh -NoProfile -Command `"& tools/e2e/m3_load.ps1 -Size 32,100 -Scenario autoaim -EditorInstance $EditorInstance -OutDir '$OutDir/m3-86-midfight' -Apply`""
    required_keyframes = @(
      "32:formed", "32:volley", "32:impact", "32:midFight",
      "100:formed", "100:volley", "100:impact", "100:midFight"
    )
    keyframe_files = [ordered]@{
      "32:formed" = "c3_formed.png"; "32:volley" = "c3_volley.png"; "32:impact" = "c3_impact.png"; "32:midFight" = "c3_autoImpact.png/c3_firing.png"
      "100:formed" = "c3_formed.png"; "100:volley" = "c3_volley.png"; "100:impact" = "c3_impact.png"; "100:midFight" = "c3_autoImpact.png/c3_firing.png"
    }
    frame_cost_source = "m2_pressure.ps1 -> m0_smoke.ps1 -Scenario Load32/Load100 -FullTier; summary.json loadFrameWindows(sailing/volley/autoAim) 与 loadWindows"
    camera_positions = "复用 m2_load.ps1 的 M3 机位：实连船先到 (123.5,64) 拍摄 formed/volley，首轮结算后到 (120,67) 拍摄 impact/autoImpact/firing"
    note = "m2_pressure.ps1 复用 M3 机位自动采集 32/100 formed/volley/impact/autoImpact/firing/cleared 截图并校验 full-tier 帧窗；m3_load.ps1 用于独立 volley/autoaim 指标核验但不自动截图。两者均在相同 Git 候选的独立副场单独开场，不得复用主场首轮分散开火替代同刻齐射。"
  }
  phase = "starting"
  play_session = $null
  log_file = $null
  first_skill = $null
  runtime = $null
  anchors = $null
  anchors_ok = $false
  formation = $null
  begin = $null
  segments = @()
  result = $null
  roster = @()
  roster_summary = $null
  screenshots = @()
  camera_restore = $null
  logs = $null
  exitCheck = $null
  stage_deploy = $null
  code_review = $null
  restore = $null
  cleanup = $null
  client_cleanup = $null
  client_perf = $null
  host_compat = $null
  gaps = @()
  error = $null
  cleanup_error = $null
  restore_error = $null
  log_error = $null
  all_passed = $false
}
try { $script:report.machine.memory_bytes = [int64](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory } catch { }
Save-Report

$originalBinding = $env:EGGY_WORKSPACE
$script:stage = [IO.Directory]::CreateTempSubdirectory("m4-soak600-").FullName
$passed = $false
$serverProbeLoaded = $false
$clientProbeLoaded = $false
$script:cameraRestored = $false
$startedPlay = $false
$stageDeployAttempted = $false
$playStopped = $false
$stNow = $null

try {
  $env:EGGY_WORKSPACE = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
  if ($LASTEXITCODE -ne 0) { throw "宿主绑定失败" }
  $workspace = ([string]$env:EGGY_WORKSPACE).Trim()
  $script:report.code_review = [ordered]@{
    pre_deploy = $null; post_deploy = $null; pre_restore = $null; post_restore = $null
  }
  $script:report.code_review.pre_deploy = Invoke-M4WorkspaceReview -Phase "pre-deploy" -Workspace $workspace -OutputDirectory $OutDir
  if ($script:report.code_review.pre_deploy.code_diff_total -ne 0 -or -not $script:report.code_review.pre_deploy.push_dry_run_reviewed) {
    Save-Report
    throw "部署前 code diff / push dry-run 审阅未通过，拒绝推送隔离 stage"
  }
  Save-Report
  $repoMainPath = Join-Path $repo "server/main.lua"
  $repoMainHashBefore = (Get-FileHash -LiteralPath $repoMainPath -Algorithm SHA256).Hash
  foreach ($realm in "client", "common", "server") {
    Copy-Item -LiteralPath $realm -Destination $script:stage -Recurse
  }
  $token = [guid]::NewGuid().ToString("N").Substring(0, 12)
  $scope = "m1_contest_loadm4$token"
  $script:report.scope = $scope
  $script:report.token = $token
  $script:suite = @{ map = $script:mapId }
  Save-Report

  Write-Host "[M4] 部署 M4 隔离档 scope=$scope"
  Set-M1Stage $script:stage $scope $false -FullTier -Persistent:$Persistent
  $repoBootContext = Join-Path $repo "server/host/boot_context.lua"
  $stageBootContext = Join-Path $script:stage "server/host/boot_context.lua"
  if (Test-Path -LiteralPath $repoBootContext) {
    if (-not (Test-Path -LiteralPath $stageBootContext)) { throw "隔离 stage 缺少原样 boot_context 文件" }
    if ((Get-FileHash -LiteralPath $repoBootContext -Algorithm SHA256).Hash -ne
        (Get-FileHash -LiteralPath $stageBootContext -Algorithm SHA256).Hash) {
      throw "隔离 stage 的 boot_context 与仓库不一致，拒绝继续"
    }
  } elseif (Test-Path -LiteralPath $stageBootContext) {
    throw "仓库无 boot_context 但隔离 stage 出现了该文件，拒绝继续"
  }
  # 只在显式开启的隔离 stage 副本中切换测试门禁，不触碰宿主启动上下文。
  $stagedMainPath = Join-Path $script:stage "server/main.lua"
  $stagedMain = [IO.File]::ReadAllText($stagedMainPath)
  $gateUpdate = Update-M4StageMainText $stagedMain -TestGate:$TestGate
  if ($gateUpdate.applied) {
    [IO.File]::WriteAllText($stagedMainPath, $gateUpdate.text, [Text.UTF8Encoding]::new($false))
  }
  if ((Get-FileHash -LiteralPath $repoMainPath -Algorithm SHA256).Hash -ne $repoMainHashBefore) {
    throw "隔离配置误改了仓库 server/main.lua，拒绝继续"
  }
  & luac -p $stagedMainPath
  if ($LASTEXITCODE -ne 0) { throw "隔离 stage main.lua 语法检查失败" }
  $script:report.host_compat = [ordered]@{
    test_gate_shim = [bool]$gateUpdate.applied
    isolation_scope_stage_only = $true
    scope = "temporary_stage_main_only"
    boot_context_untouched = $true
    boot_context_shim = $false
    test_gate_mode = $gateUpdate.mode
    test_gate_switch = if ($TestGate) { "-TestGate" } else { "off" }
  }
  $idleDeadline = [DateTime]::UtcNow.AddSeconds(40)
  while ($true) {
    $pre = Get-EditorStatus
    if ($pre.edit_mode -eq $true -and $pre.in_game_runtime -eq $false -and $pre.editor_state -eq "idle") {
      $dirtyProbe = Invoke-CliJson -CliArgs @("map", "dirty") -AllowFail
      if ($dirtyProbe.ExitCode -eq 0 -and $dirtyProbe.Data.dirty -eq $false) { break }
    }
    if ([DateTime]::UtcNow -ge $idleDeadline) { throw "部署前编辑器未回到空闲且已保存状态" }
    Start-Sleep -Milliseconds 800
  }
  $stageDeployAttempted = $true
  $script:report.stage_deploy = Install-M1Build $script:stage
  $script:report.code_review.post_deploy = Invoke-M4WorkspaceReview -Phase "post-deploy" -Workspace $workspace -OutputDirectory $OutDir
  Save-Report
  if ($script:report.code_review.post_deploy.code_diff_total -ne 0 -or -not $script:report.code_review.post_deploy.push_dry_run_reviewed) {
    throw "部署 stage 后 code diff / push dry-run 审阅未通过"
  }
  if ((Get-EditorStatus).editor_state -ne "idle") { throw "部署后编辑器不是空闲编辑态" }
  $proc = Get-M4EditorProcess
  $script:editorPid = $proc.Id
  $script:editorCreated = $proc.StartTime
  $script:report.editor.pid = $proc.Id
  Save-Report

  $script:report.phase = "play"
  Save-Report
  Start-Playtest
  $startedPlay = $true
  try {
    $stNow = Wait-EditorState -Target "playing" -TimeoutSec 90
  } catch {
    $stLate = Get-EditorStatus
    if ($stLate.editor_state -eq "idle" -and $stLate.in_game_runtime -ne $true) {
      throw "play start 未进入试玩，编辑器仍为空闲"
    }
    throw
  }
  $script:report.play_session = [string]$stNow.play_session
  $script:report.log_file = [string]$stNow.log_file
  if (-not $script:report.play_session) { throw "试玩会话标识为空" }
  Save-Report
  Start-Sleep -Seconds 3

  Confirm-M4Runtime
  Save-Report
  try {
    $diagSource = @'
local main = require('server.main')
local world = game:GetService('World')
local ctx = main.runtime.hooks and main.runtime.hooks.bootContext
local desc = world:GetDescendants() or {}
local spawns = 0
for i = 1, #desc do
  local unit = desc[i]
  local ok, isSpawn = pcall(function() return unit:IsA('SpawnLocationUnit') end)
  if ok and isSpawn then spawns = spawns + 1 end
end
local gates = main.testGates or {}
return string.format('M4_DIAG spawnPoints=%d desc=%d nowSpawns=%d ctxWorld=%s isStudio=%s host=%s localBot=%s gateReason=%s',
  #main.runtime.registry.spawnPoints, #desc, spawns, tostring(ctx and ctx.world ~= nil),
  tostring(ctx and ctx.isStudio), tostring(ctx and ctx.hostIdentity),
  tostring(gates.localBotEnabled), tostring(gates.reason))
'@
    $script:report.boot_diag = Invoke-DuelCode server $diagSource
    Save-Report
  } catch {
    $script:report.boot_diag = "error: " + [string]$_
    Save-Report
  }
  Confirm-FirstSkill
  Wait-M4PlayerReady | Out-Null
  $script:report.anchors = Get-M4Anchors
  $script:report.anchors_ok = [bool]$script:anchorsOk
  $script:report.phase = "probes"
  Save-Report
  if (-not $script:anchorsOk) { throw "港门/宝箱机位锚点读取失败，拒绝带无效机位开始实测" }

  Read-DuelProbe server m4_soak600_probe | Out-Null
  $serverProbeLoaded = $true
  $viewLine = Invoke-DuelCode client $m4ViewSource
  $initialView = Read-ProbeFields $viewLine "M4_VIEW"
  if ($initialView.run -cne $script:clientRun) { throw "客户端探针运行号不匹配 $viewLine" }
  $clientProbeLoaded = $true

  $script:report.phase = "forming"
  $startCommand = if ($TargetedSupplement) { "start_targeted()" } else { "start()" }
  $startFields = Read-M4Probe $startCommand
  if ($startFields.phase -notin @("forming", "arming", "ready", "soaking")) { throw "探针启动阶段异常 $($startFields.phase)" }
  $formationDeadline = [DateTime]::UtcNow.AddSeconds($(if ($TargetedSupplement) { 180 } else { 480 }))
  $formation = $null
  $aimArmed = $false
  while ([DateTime]::UtcNow -lt $formationDeadline) {
    $sample = Read-M4Probe "read()"
    $formation = $sample
    if ($sample.phase -in @("ready", "soaking")) { break }
    if ($sample.phase -eq "failed" -or $sample.error -ne "none") { throw "集结失败 $($sample.error)" }
    if ($sample.phase -eq "formed" -and -not $aimArmed) {
      $armFields = Read-M4Probe "arm()"
      $aimArmed = $true
      $formation = $armFields
      if ($armFields.error -ne "none") { throw "自瞄开启失败 $($armFields.error)" }
      continue
    }
    Start-Sleep -Milliseconds 600
  }
  if (-not $formation -or $formation.phase -notin @("ready", "soaking")) { throw "集结或自瞄开启超时" }
  $script:report.formation = [ordered]@{
    spawned = [int]$formation.spawned
    departed = [int]$formation.departed
    enabled = [int]$formation.enabled
    formed8 = (ConvertTo-M4Number $formation.formed8)
    formed32 = (ConvertTo-M4Number $formation.formed32)
    formed64 = (ConvertTo-M4Number $formation.formed64)
    formed100 = (ConvertTo-M4Number $formation.formed100)
    formed = (ConvertTo-M4Number $formation.formed)
    aim_wait = (ConvertTo-M4Number $formation.aimWait)
    capacity = [int]$formation.capacity
    capacity_mode = $formation.capacityMode
    observer = $formation.observer
  }
  Save-Report

  $beginFields = Read-M4Probe "begin()"
  if ($beginFields.phase -ne "soaking" -or $beginFields.state -ne "running") { throw "实测窗口未启动 $($beginFields.state)" }
  $script:report.begin = [ordered]@{
    attempt = [int]$beginFields.attempt
    window_start = (ConvertTo-M4Number $beginFields.windowStart)
    roster = [int]$beginFields.roster
    capacity = [int]$beginFields.capacity
    observer = $beginFields.observer
  }
  $script:report.phase = "soaking"
  Save-Report
  # 丢弃注入到 begin 之间的初始客户端窗，之后每段 split 与实际 10 秒段对齐。
  Read-M4View "split()" | Out-Null

  $shotsTaken = @{}
  $shotPlan = if ($TargetedSupplement) { Get-M4TargetedShotPlan } else { Get-M4ShotPlan $script:report.anchors }
  $nextSeg = 1
  $loopStart = [DateTime]::UtcNow
  if ($TargetedSupplement) {
    while ($true) {
      $read = Read-M4Probe "read()"
      if ($read.error -ne "none") { throw "定向探针失败 $($read.error)" }
      if ($read.phase -eq "soaking" -or $read.phase -eq "completed") {
        $isCompleted = $read.phase -eq "completed"
        $elapsed = ConvertTo-M4Number $read.elapsed
        $stageNow = [string]$read.targetedStage
        foreach ($shot in $shotPlan) {
          if ($shotsTaken.ContainsKey($shot.key)) { continue }
          $match = $false
          switch ($shot.stage) {
            "soften" { $match = ($stageNow -eq "soften" -and $elapsed -ge [double]$shot.minElapsed) }
            "kills" { $match = ([int]$read.targetedBoardAceKills -ge 1 -and $stageNow -in @("victim_kills", "ace_kills", "transit", "done")) }
            "gateIn" { $match = ($stageNow -eq "transit" -and [int]$read.godlikeGateIn -ge 1 -and [int]$read.godlikeCenter -eq 0) }
            "center" { $match = ([int]$read.godlikeCenter -ge 1) }
            "gateOut" { $match = ([int]$read.godlikeGateOut -ge 1) }
            "done" { $match = ($stageNow -eq "done") }
          }
          if ($match) {
            Ensure-M4ObserverAlive
            $coords = $shot.coords
            $cameraProof = Set-M4Camera $coords[0] $coords[1] $coords[2] $coords[3] $coords[4] $coords[5]
            $cameraBefore = $null
            if ($cameraProof.ok) {
              $cameraBefore = Test-M4CameraState
              if (-not $cameraBefore.ok) {
                $cameraProof = Set-M4Camera $coords[0] $coords[1] $coords[2] $coords[3] $coords[4] $coords[5]
                if ($cameraProof.ok) { $cameraBefore = Test-M4CameraState }
              }
            }
            Capture-M4Shot -Key $shot.key -Name $shot.name -Category $shot.category -Meta @{
              server_segment = 0; elapsed = $elapsed
            } -CameraProof $cameraProof -CameraBefore $cameraBefore | Out-Null
            $shotsTaken[$shot.key] = $true
          }
        }
        if ($isCompleted) {
          Ensure-M4ObserverAlive
          $script:report.result = $read
          break
        }
        if ($elapsed -gt 240) { throw "定向窗口超时 elapsed=$elapsed" }
      } elseif ($read.phase -eq "failed" -or $read.phase -eq "stopped") {
        throw "定向探针提前终止 phase=$($read.phase) state=$($read.state)"
      }
      if ((([DateTime]::UtcNow - $loopStart).TotalSeconds) -gt 300) { throw "定向编排循环超时" }
      Start-Sleep -Milliseconds 250
    }
  } else {
    while ($true) {
      $read = Read-M4Probe "read()"
      if ($read.error -ne "none") { throw "探针失败 $($read.error)" }
      if ($read.phase -eq "soaking") {
        $segNow = [int]$read.segment
        while ($nextSeg -lt $segNow -and $nextSeg -le 60) {
          Save-M4Segment $nextSeg | Out-Null
          $nextSeg++
        }
        $elapsed = ConvertTo-M4Number $read.elapsed
        foreach ($shot in $shotPlan) {
          if (-not $shotsTaken.ContainsKey($shot.key) -and $elapsed -ge [double]$shot.at) {
            $coords = $shot.coords
            $cameraProof = Set-M4Camera $coords[0] $coords[1] $coords[2] $coords[3] $coords[4] $coords[5]
            $cameraBefore = $null
            if ($cameraProof.ok) {
              $cameraBefore = Test-M4CameraState
              if (-not $cameraBefore.ok) {
                $cameraProof = Set-M4Camera $coords[0] $coords[1] $coords[2] $coords[3] $coords[4] $coords[5]
                if ($cameraProof.ok) { $cameraBefore = Test-M4CameraState }
              }
            }
            Capture-M4Shot -Key $shot.key -Name $shot.name -Category $shot.category -Meta @{
              server_segment = $segNow; elapsed = $elapsed
            } -CameraProof $cameraProof -CameraBefore $cameraBefore | Out-Null
            $shotsTaken[$shot.key] = $true
          }
        }
        if ($elapsed -gt 660) { throw "600 秒窗口超时 elapsed=$elapsed" }
      } elseif ($read.phase -eq "completed") {
        while ($nextSeg -le 60) {
          $isLast = ($nextSeg -eq 60)
          Save-M4Segment $nextSeg -FinalFlush -NoClientSplit:(-not $isLast) | Out-Null
          $nextSeg++
        }
        $script:report.result = $read
        break
      } elseif ($read.phase -eq "failed" -or $read.phase -eq "stopped") {
        throw "探针提前终止 phase=$($read.phase) state=$($read.state)"
      }
      if ((([DateTime]::UtcNow - $loopStart).TotalSeconds) -gt 720) { throw "600 秒编排循环超时" }
      Start-Sleep -Milliseconds 1000
    }
  }
  Save-Report

  $script:report.phase = "cleanup"
  $script:report.camera_restore = Restore-M4Camera
  $script:cameraRestored = [bool]$script:report.camera_restore.ok
  Save-Report
  Read-M4Probe "stop()" | Out-Null
  $cleanDeadline = [DateTime]::UtcNow.AddSeconds(240)
  $finalLine = $null
  while ([DateTime]::UtcNow -lt $cleanDeadline) {
    $sample = Read-M4Probe "read()"
    $finalLine = $sample
    if ($sample.cleaned -eq "true") { break }
    Start-Sleep -Milliseconds 1500
  }
  if (-not $finalLine -or $finalLine.cleaned -ne "true") {
    throw "服务端清场超时 ships=$($finalLine.ships) occupied=$($finalLine.occupied) inFlight=$($finalLine.inFlight) botLeases=$($finalLine.botLeases) pending=$($finalLine.pending) unresolved=$($finalLine.unresolved)"
  }
  $script:report.result = $finalLine
  $script:report.cleanup = $finalLine
  Save-Report

  $roster = Read-M4Detail
  $script:report.roster = $roster
  $fired = @($roster | Where-Object { $_.acceptedFires -ge 1 }).Count
  $operatedFired = @($roster | Where-Object { $_.acceptedFires -ge 1 -and $_.operated }).Count
  $script:report.roster_summary = [ordered]@{
    total = $roster.Count
    fired_once = $fired
    operated_and_fired_once = $operatedFired
  }
  Save-Report

  # 客户端探针最终指标与清理
  try {
    $clientStop = [string](Invoke-DuelCode client "local p = require('client.main').m4SoakView if p then return p.stop() end return 'M4_VIEW stopped'")
    $script:report.client_cleanup = $clientStop
    $script:report.client_perf = ConvertTo-M4ViewMetrics $clientStop
  } catch {
    $script:report.client_cleanup = "error: " + [string]$_
    $script:report.client_perf = $null
  }
  Save-Report

  if ($startedPlay -and -not $KeepPlaying) {
    $stEnd = Get-EditorStatus
    if ($stEnd.in_game_runtime -eq $true) {
      if ($stNow -and $stEnd.play_session -ne $script:report.play_session) { throw "试玩会话已切换" }
      Invoke-CliJson -CliArgs @("play", "stop", "--wait-idle") | Out-Null
      $idle = Wait-EditorState -Target "idle" -TimeoutSec 90
      $playStopped = $true
      $logPath = Resolve-M4SessionLog ([string]$stNow.log_file) ([string]$script:report.play_session)
      $script:report.resolved_log_file = $logPath
      try {
        Confirm-PlaytestExit $idle $logPath
      } finally {
        try {
          Save-M4PlayLog $logPath
        } catch {
          $script:report.log_error = [string]$_
          Write-Warning "[M4] 日志归档失败 $_"
        }
      }
    }
  }
  $passed = $true
} catch {
  $script:report.error = [string]$_
  $script:report.failed_at = $_.ScriptStackTrace
  Write-Warning "[M4] 失败: $_"
} finally {
  if ($clientProbeLoaded -and -not $script:cameraRestored) {
    try {
      $script:report.camera_restore = Restore-M4Camera
      $script:cameraRestored = $true
      Save-Report
    } catch {
      Write-Warning "[M4] 相机恢复失败 $_"
    }
  }
  if ($serverProbeLoaded -and -not $playStopped) {
    try {
      $cur = Invoke-DuelCode server "local p = require('server.main').m4Soak600Probe if p then return p.read() end return 'M4_SOAK gone'"
      if ($cur -notmatch "cleaned=true" -or $cur -notmatch "phase=stoppedClean") {
        Invoke-DuelCode server "return require('server.main').m4Soak600Probe.stop()" | Out-Null
      }
    } catch { }
  }
  if ($startedPlay -and -not $playStopped -and -not $KeepPlaying) {
    try {
      $stEnd = Get-EditorStatus
      if ($stEnd.in_game_runtime -eq $true) {
        Invoke-CliJson -CliArgs @("play", "stop", "--wait-idle") | Out-Null
        $idle = Wait-EditorState -Target "idle" -TimeoutSec 90
        $playStopped = $true
        $logPath = Resolve-M4SessionLog ([string]$stNow.log_file) ([string]$script:report.play_session)
        $script:report.resolved_log_file = $logPath
        try {
          Confirm-PlaytestExit $idle $logPath
        } finally {
          if ($serverProbeLoaded) {
            try { Save-M4PlayLog $logPath } catch { $script:report.log_error = [string]$_ }
          }
        }
      }
    } catch {
      $script:report.cleanup_error = [string]$_
      Write-Warning "[M4] 退出或日志核对失败 $_"
    }
  }
  if ($stageDeployAttempted) {
    try {
      if (-not $workspace) {
        $workspace = ([string](& lua -e 'print((assert(require("tools.eggy_workspace").resolve())))')).Trim()
      }
      try {
        $script:report.code_review.pre_restore = Invoke-M4WorkspaceReview -Phase "pre-restore" -Workspace $workspace -OutputDirectory $OutDir
      } catch {
        $script:report.code_review.pre_restore = [ordered]@{
          phase = "pre-restore"; code_diff_total = $null; push_dry_run_reviewed = $false; error = [string]$_
        }
      }
      Save-Report
      $restored = $false
      $restoreInstall = $null
      for ($tryIndex = 0; $tryIndex -lt 3 -and -not $restored; $tryIndex++) {
        try {
          $restoreInstall = Install-M1Build $repo -Restore
          $restored = $true
        } catch {
          if ($tryIndex -ge 2) { throw }
          Start-Sleep -Seconds 2
        }
      }
      $script:report.code_review.post_restore = Invoke-M4WorkspaceReview -Phase "post-restore" -Workspace $workspace -OutputDirectory $OutDir
      $postReview = $script:report.code_review.post_restore
      $savedAfterRestore = $false
      $dirtyAfterRestore = (Invoke-CliJson -CliArgs @("map", "dirty") -AllowFail).Data.dirty
      if ($dirtyAfterRestore -eq $true) {
        Invoke-CliJson -CliArgs @("map", "save") | Out-Null
        $savedAfterRestore = $true
      }
      $script:report.restore = [ordered]@{
        editor_verified = [bool]$restoreInstall.editor_verified
        code_diff_total = [int]$postReview.code_diff_total
        code_diff = $postReview.code_diff
        show_diff_file = $postReview.show_diff_file
        push_dry_run_reviewed = [bool]$postReview.push_dry_run_reviewed
        push_dry_run_file = $postReview.push_dry_run_file
        pre_restore_reviewed = [bool]$script:report.code_review.pre_restore.push_dry_run_reviewed
        saved_after_restore = $savedAfterRestore
        deploy_plan = [string]$restoreInstall.plan
      }
      Save-Report
      if ($postReview.code_diff_total -ne 0) {
        throw "恢复后绑定宿主与编辑器仍有 $($postReview.code_diff_total) 处代码差异"
      }
      if (-not $postReview.push_dry_run_reviewed) {
        throw "恢复后 code push --dry-run --show-diff 审阅未通过"
      }
      if (-not $restoreInstall.editor_verified) {
        throw "恢复仓库版本后未取得 editor_verified=true"
      }
    } catch {
      $script:report.restore_error = [string]$_
      Write-Warning "[M4] 恢复仓库版本失败 $_"
    }
  }
  $env:EGGY_WORKSPACE = $originalBinding
  try {
    $resolved = (Resolve-Path -LiteralPath $script:stage).ProviderPath
    if ((Split-Path $resolved -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\', '/') -and
        (Split-Path $resolved -Leaf) -like 'm4-soak600-*') {
      Remove-Item -LiteralPath $resolved -Recurse -Force
    }
  } catch { }
}

# ===== 汇总与判定 =====
$segments = @($script:report.segments)
$segOk = @($segments | Where-Object { $_.acceptedFires -ge 1 -and $_.shipToShipHits -ge 1 }).Count
$result = $script:report.result
$rosterSummary = $script:report.roster_summary
$expectedShots = Get-M4ShotPlan $script:report.anchors
$shotBad = @($script:report.screenshots | Where-Object { -not $_.evidence_valid })
$shotGaps = @(Get-M4ShotGaps $script:report.screenshots $expectedShots)
if ($TargetedSupplement) {
  $targetedShots = Get-M4TargetedShotPlan
  $targetedShotGaps = @(Get-M4ShotGaps $script:report.screenshots $targetedShots)
  $targetedGaps = @(Get-M4TargetedOutcomeGaps $script:report)
  $targetedCodeGaps = @(Get-M4CodeReviewGaps $script:report.code_review)
  $targetedRestoreGaps = @(Get-M4RestoreGaps $script:report.restore $script:report.code_review)
  $targetedExitOk = $script:report.exitCheck -and $script:report.exitCheck.trace -eq "FRESH_COMPLETE" -and
    $script:report.exitCheck.errors -eq 0 -and $script:report.exitCheck.warnings -eq 0 -and
    $script:report.exitCheck.dirty -eq $false
  $targetedCodeDiffOk = $script:report.exitCheck -and $script:report.exitCheck.codeDiff -and
    [int]$script:report.exitCheck.codeDiff.differs -eq 0 -and [int]$script:report.exitCheck.codeDiff.'only-on-map' -eq 0 -and
    [int]$script:report.exitCheck.codeDiff.'only-local' -eq 0
  $targetedLogOk = $script:report.logs -and $script:report.logs.complete -eq $true -and
    $script:report.logs.client_error_count -eq 0 -and $script:report.logs.server_error_count -eq 0 -and
    $script:report.logs.client_warning_count -eq 0 -and $script:report.logs.server_warning_count -eq 0
  $targetedRosterOk = $rosterSummary -and $rosterSummary.total -eq 17 -and
    $rosterSummary.fired_once -eq 17 -and $rosterSummary.operated_and_fired_once -eq 17
  $targetedCleanOk = $result -and $result.cleaned -eq "true" -and $result.targeted -eq "true"
  $targetedFormationOk = $script:report.formation -and $script:report.formation.spawned -eq 17 -and
    $script:report.formation.departed -eq 17
  $targetedCameraOk = $script:report.camera_restore -and $script:report.camera_restore.ok -eq $true
  $targetedGaps += @($targetedShotGaps)
  $targetedGaps += @($targetedCodeGaps)
  $targetedGaps += @($targetedRestoreGaps)
  if (-not $targetedRosterOk) { $targetedGaps += "定向 17 名机器人未全部操船并受理开火：$($rosterSummary.operated_and_fired_once)/$($rosterSummary.total) fires=$($rosterSummary.fired_once)" }
  if (-not $targetedCleanOk) { $targetedGaps += "定向探针清场不完整 cleaned=$($result.cleaned)" }
  if (-not $targetedFormationOk) { $targetedGaps += "定向集结 17 人未全部出港" }
  if (-not $targetedExitOk) { $targetedGaps += "定向退场日志或地图保存异常" }
  if (-not $targetedCodeDiffOk) { $targetedGaps += "退出后宿主代码差异不为 0/0/0" }
  if (-not $targetedLogOk) { $targetedGaps += "定向双端日志错误/警告非 0 或不完整" }
  if ($script:report.screenshots.Count -ne $targetedShots.Count) {
    $targetedGaps += "定向截图数量 $($script:report.screenshots.Count)/$($targetedShots.Count)"
  }
  if (-not $targetedCameraOk) { $targetedGaps += "定向相机未恢复" }
  $script:report.gaps = $targetedGaps
  $script:report.all_passed = $passed -and -not $script:report.error -and -not $script:report.cleanup_error -and
    -not $script:report.restore_error -and -not $script:report.log_error -and $targetedGaps.Count -eq 0
  if ($script:report.all_passed) { $script:report.phase = "complete" }
  Save-Report
  Write-Host "[M4-TARGETED] all_passed=$($script:report.all_passed) stage=$($result.targetedStage) godlike=$($result.godlike) maxStreak=$($result.maxStreak) gate=$($result.godlikeGateIn)/$($result.godlikeCenter)/$($result.godlikeGateOut) screenshots=$($script:report.screenshots.Count - @($script:report.screenshots | Where-Object { -not $_.evidence_valid }).Count)/$($targetedShots.Count) 目录 $OutDir"
  if ($targetedGaps.Count -gt 0) {
    Write-Host "[M4-TARGETED] 缺口 $($targetedGaps.Count) 条："
    foreach ($gap in $targetedGaps) { Write-Host "  - $gap" }
  }
  if (-not $script:report.all_passed) { exit 1 }
  exit 0
}
$perfGaps = @(Get-M4PerformanceGaps $script:report)
$segmentGaps = @(Get-M4SegmentGaps $segments)
$formationGaps = @(Get-M4FormationGaps $script:report)
$outcomeGaps = @(Get-M4OutcomeGaps $result)
$codeReviewGaps = @(Get-M4CodeReviewGaps $script:report.code_review)
$restoreGaps = @(Get-M4RestoreGaps $script:report.restore $script:report.code_review)
$exitOk = $script:report.exitCheck -and $script:report.exitCheck.trace -eq "FRESH_COMPLETE" -and
  $script:report.exitCheck.errors -eq 0 -and $script:report.exitCheck.warnings -eq 0 -and
  $script:report.exitCheck.dirty -eq $false
$exitCodeDiff = $script:report.exitCheck -and $script:report.exitCheck.codeDiff -and
  [int]$script:report.exitCheck.codeDiff.differs -eq 0 -and [int]$script:report.exitCheck.codeDiff.'only-on-map' -eq 0 -and
  [int]$script:report.exitCheck.codeDiff.'only-local' -eq 0
$logOk = $script:report.logs -and $script:report.logs.complete -eq $true -and
  $script:report.logs.client_error_count -eq 0 -and $script:report.logs.server_error_count -eq 0 -and
  $script:report.logs.client_warning_count -eq 0 -and $script:report.logs.server_warning_count -eq 0
$resultOk = $result -and $result.cleaned -eq "true" -and $result.state -eq "completed_pass" -and
  $result.allSegmentsFireHit -eq "true"
$rosterOk = $rosterSummary -and $rosterSummary.total -eq 100 -and $rosterSummary.operated_and_fired_once -eq 100
$segmentsOk = ($segOk -eq 60 -and $segments.Count -eq 60 -and $segmentGaps.Count -eq 0)
$reviewOk = ($codeReviewGaps.Count -eq 0)
$restoreOk = ($restoreGaps.Count -eq 0)
$cameraRestoreOk = $script:report.camera_restore -and $script:report.camera_restore.ok -eq $true
$anchorsOk = $script:report.anchors_ok -eq $true
$shotsOk = ($shotGaps.Count -eq 0) -and ($script:report.screenshots.Count -eq $expectedShots.Count)

$gaps = @()
if (-not $segmentsOk) { $gaps += "分段未满 60/60 且每段有火有命中：有效段 $segOk/$($segments.Count)" }
if (-not $rosterOk) { $gaps += "100 名机器人并非每人均有 oper+accepted fire：$($rosterSummary.operated_and_fired_once)/$($rosterSummary.total)" }
$gaps += @($formationGaps)
$gaps += @($outcomeGaps)
$gaps += @($perfGaps)
$gaps += @($segmentGaps)
$gaps += @($shotGaps)
$gaps += @($codeReviewGaps)
$gaps += @($restoreGaps)
if (-not $anchorsOk) { $gaps += "港门/宝箱机位锚点读取失败，无法证明定点机位有效" }
if (-not $cameraRestoreOk) { $gaps += "相机未恢复到采集前状态：$($script:report.camera_restore.line)" }
if ($script:report.logs) {
  if ($script:report.logs.error_count -gt 0 -or $script:report.logs.warning_count -gt 0) {
    $gaps += "双端日志 error=$($script:report.logs.error_count) warning=$($script:report.logs.warning_count)"
  }
  if ($script:report.logs.truncated) { $gaps += "play.log 被 max-bytes 截断" }
}
if ($script:report.exitCheck -and $script:report.exitCheck.warnings -gt 0) {
  $gaps += "closed trace warning=$($script:report.exitCheck.warnings)"
}
$script:report.gaps = $gaps
$script:report.all_passed = $passed -and -not $script:report.error -and -not $script:report.cleanup_error -and
  -not $script:report.restore_error -and -not $script:report.log_error -and
  $resultOk -and $rosterOk -and $segmentsOk -and $exitOk -and $exitCodeDiff -and $logOk -and
  $reviewOk -and $restoreOk -and $shotsOk -and $formationGaps.Count -eq 0 -and $outcomeGaps.Count -eq 0 -and
  $perfGaps.Count -eq 0 -and $cameraRestoreOk -and $anchorsOk -and $gaps.Count -eq 0
if ($script:report.all_passed) { $script:report.phase = "complete" }
Save-Report
Write-Host "[M4] all_passed=$($script:report.all_passed) segments=$segOk/60 roster=$($rosterSummary.operated_and_fired_once)/100 screenshots_valid=$($script:report.screenshots.Count - $shotBad.Count)/$($script:report.screenshots.Count) 目录 $OutDir"
if ($gaps.Count -gt 0) { Write-Host "[M4] 缺口 $($gaps.Count) 条："; foreach ($gap in $gaps) { Write-Host "  - $gap" } }
if (-not $script:report.all_passed) { exit 1 }
exit 0
