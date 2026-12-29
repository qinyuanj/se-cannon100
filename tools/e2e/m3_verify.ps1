# 在仓库根运行，缺省只输出离线预检清单。-Prepare 在本机生成供集中验收注入的文件。
# 先执行 server.lua。将同局返回的完整字符串交给 client.main 的 m3Verify = { ticket = 回执 }，
# 再执行 client.lua，读取 m3Verify.status，超时调用 m3Verify.stop()。另注入 #78 的主屏自测。
[CmdletBinding(DefaultParameterSetName="Plan")]
param(
  [Parameter(ParameterSetName="Prepare")][switch]$Prepare,
  [Parameter(ParameterSetName="Check")][switch]$VerifyOnly,
  [Parameter(ParameterSetName="Prepare")][string]$TestScope,
  [string]$OutDir,
  [Parameter(ParameterSetName="Prepare")][Parameter(ParameterSetName="Check")][int]$HullFrom = 1,
  [Parameter(ParameterSetName="Prepare")][Parameter(ParameterSetName="Check")][Nullable[int]]$HullTo
)
$ErrorActionPreference = "Stop"
$plan = & lua -e "print(require('dkjson').encode(require('tools.e2e.m3_verify_probe').plan()))"
if ($LASTEXITCODE -ne 0) { throw "生成 M3 预检清单失败" }
if (-not $Prepare -and -not $VerifyOnly) { return $plan }

$matrix = $plan | ConvertFrom-Json
$HullTo ??= $matrix.hulls.Count
if ($HullFrom -lt 1 -or $HullFrom -gt $HullTo -or $HullTo -gt $matrix.hulls.Count) {
  throw "外观范围须满足 1 <= HullFrom <= HullTo <= $($matrix.hulls.Count)"
}

function Read-M3Messages([string]$Side, [string]$Tag) {
  # Studio 原始日志把 print 的字符串放在成对的引号内。只去掉完整外层，保留截断检测。
  foreach ($line in $log) {
    if (-not $line.Contains($Tag)) { continue }
    if ($line -cnotmatch "^(?:\[\d\d:\d\d:\d\d\.\d{3}\] )?\[info/$Side\]\s+(\x22?)([^\x22]+)\1$") {
      throw "$Side 日志来源或引号不完整"
    }
    $Matches[2]
  }
}

function Read-M3Evidence([string]$Side, [string[]]$Expected) {
  $tag = "suite=m3_preflight parent=$parent realm=$Side run="
  $lines = @(Read-M3Messages $Side $tag)
  $prefix = '^\[TEST\]\[E2E\]'
  if ($lines.Count -ne $Expected.Count + 3 -or
      $lines[0] -cnotmatch "$prefix BEGIN $tag(\S+) (build=\S+ protocol=\d+)$") {
    throw "$Side 运行记录不全或 BEGIN 无效"
  }
  $run, $version = $Matches[1], $Matches[2]
  $identity = $tag + [regex]::Escape($run)
  if ($lines[1] -cnotmatch "$prefix CASE $identity id=ready (entry=\S+ voyage=\S+)$") {
    throw "$Side 缺入场或出船记录"
  }
  $voyage = $Matches[1]
  $pending = [Collections.Generic.HashSet[string]]::new($Expected, [StringComparer]::Ordinal)
  $sideHits = @()
  foreach ($line in $lines[2..($lines.Count - 2)]) {
    if ($line -cnotmatch "$prefix CASE $identity id=(\S+)(.*)$" -or -not $pending.Remove($Matches[1])) {
      throw "$Side 检查点重复、串局或未知"
    }
    $id, $fields = $Matches[1], $Matches[2]
    if ($id -cin $matrix.gates) {
      if ($fields -cnotmatch '^ out=clear in=clear left=(hit|clear) right=(hit|clear)$') { throw "$id 缺双向结果" }
      if ($fields.Contains("hit")) { $sideHits += "$id$fields" }
    } elseif ($id -ceq 'first_screen') {
      if ($fields -cne ' hud=panel_m3HudRoot floor_visible=false') { throw "主屏或大地板回读异常" }
    } elseif ($fields) { throw "$Side 检查点格式异常" }
  }
  if ($pending.Count -or $lines[-1] -cnotmatch "$prefix RESULT $identity status=PASS$") {
    throw "$Side 终态失败或有漏项"
  }
  return @{ run = $run; version = $version; voyage = $voyage; sideHits = $sideHits }
}

if ($VerifyOnly) {
  $parent = Get-Content -LiteralPath (Join-Path $OutDir "parent.txt") -Raw
  if ($parent -cnotmatch '^[a-f0-9]{32}\z') { throw "无效预检编号" }
  $log = Get-Content -LiteralPath (Join-Path $OutDir "play.log") -Encoding utf8
  $server = Read-M3Evidence server ($matrix.gates + $matrix.routes.id)
  $hulls = $matrix.hulls[($HullFrom - 1)..($HullTo - 1)]
  $client = Read-M3Evidence client (@("first_screen") + $matrix.images + $hulls.id)
  if ($server.run -ceq $client.run -or $server.version -cne $client.version -or $server.voyage -cne $client.voyage) {
    throw "双端版本、运行号或航次不匹配"
  }
  # #78 的主动自测由后台单独注入。截图请求只证明采集时点，实际画面另核。
  $ui = @(Read-M3Messages client '[TEST:')
  $checks = @(
    '五个入口', '固定五个弹位', '第1格实心弹', '第2格霰弹', '第3格链弹', '第4格爆破弹', '第5格燃烧弹',
    '切换前五', '恢复前五', '打开统计', '实时九列', '历史三列', '关闭统计', '打开活动', '七日签到', '关闭活动'
  )
  $missing = $checks.Where({ $ui -cnotcontains "[TEST:PASS] $_" })
  if ($ui.Count -ne $checks.Count + 3 -or $ui[0] -cne '[TEST:BEGIN] m3_ui_hud' -or
      $ui[-1] -cne "[TEST:END] m3_ui_hud | passed=$($checks.Count) failed=0" -or
      $missing.Count -or $ui -cnotcontains '[TEST:SCREENSHOT_REQUEST] m3_hud') {
    throw "本局 M3 主屏自测缺项或失败"
  }
  return (@{
    hull_from = $HullFrom; hull_to = $HullTo; hull_count = $hulls.Count; batch_passed = $true
    preflight_passed = $hulls.Count -eq $matrix.hulls.Count
    all_passed = $false; side_hits = $server.sideHits
  } | ConvertTo-Json -Compress)
}
if ($TestScope -cnotmatch '^m1_contest_m3[a-z0-9]+\z' -or $TestScope.Length -gt 50 -or
    [string]::IsNullOrWhiteSpace($OutDir)) { throw "准备注入需要独立的 -TestScope 和 -OutDir" }

$parent = [guid]::NewGuid().ToString("N")
$probe = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $PSScriptRoot "m3_verify_probe.lua")
$common = @"
local verify = (function()
$probe
end)()
"@
. (Join-Path $PSScriptRoot "m2_hulls.ps1")
$hull = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $PSScriptRoot "m2_hull_probe.lua")
# 只换 M2 已约定的配置行，装配、跟随、弹道与清理都执行原探针。
foreach ($anchor in @(
  'local targetTier = 1', 'local skinKey = ""', 'local tenKillScaled = false',
  'local direction = "up"', 'local fromKey = "ship_lv2"', 'local expectedPresetUri = ""',
  'local expectedCannon = 3', 'local expectedTorpedo = 1', 'local runTag = "offline"'
)) {
  $hull = Set-M2HullProbeLine $hull $anchor ""
}
# 现行 ship_presentation 按快照连杀重算体积，M2 模板只在创建时传入倍率。
$snapshot = '  ownSnapshot.combat = { hp = ship.maxHp, hullTier = ship.hullTier, skin = ship.skinKey }'
$streak = '  ownSnapshot.combat.streak = tenKillScaled and require("common.domain.bounty_rules").GODLIKE_STREAK or 0'
$hull = Set-M2HullProbeLine $hull $snapshot ($snapshot + "`n" + $streak)
$client = @"
$common
local function hull(targetTier, skinKey, tenKillScaled, direction, fromKey, expectedPresetUri, expectedCannon, expectedTorpedo, runTag)
$hull
end
return verify.start("client", "$TestScope", "$parent", hull, $HullFrom, $HullTo)
"@
$server = @"
$common
return verify.start("server", "$TestScope", "$parent")
"@
if (Test-Path -LiteralPath $OutDir) {
  if (Get-ChildItem -LiteralPath $OutDir -Force) { throw "预检输出需要空目录" }
} else {
  New-Item -Type Directory -Path $OutDir | Out-Null
}
$client | Out-File -LiteralPath (Join-Path $OutDir "client.lua") -NoClobber -Encoding utf8NoBOM
$server | Out-File -LiteralPath (Join-Path $OutDir "server.lua") -NoClobber -Encoding utf8NoBOM
$parent | Out-File -LiteralPath (Join-Path $OutDir "parent.txt") -NoClobber -NoNewline -Encoding utf8NoBOM
